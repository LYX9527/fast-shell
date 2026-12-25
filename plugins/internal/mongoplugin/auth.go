package mongoplugin

import (
	"context"
	"crypto/hmac"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"strconv"
	"strings"
)

const (
	MechSCRAMSHA256 = "SCRAM-SHA-256"
	MechSCRAMSHA1   = "SCRAM-SHA-1"
)

// pbkdf2Key implements RFC 2898 PBKDF2-HMAC using Go standard library crypto/hmac.
func pbkdf2Key(password, salt []byte, iter, keyLen int, h func() hash.Hash) []byte {
	prf := hmac.New(h, password)
	hashLen := prf.Size()
	numBlocks := (keyLen + hashLen - 1) / hashLen

	var blockIdxBuf [4]byte
	dk := make([]byte, 0, numBlocks*hashLen)
	u := make([]byte, hashLen)
	t := make([]byte, hashLen)

	for block := 1; block <= numBlocks; block++ {
		prf.Reset()
		prf.Write(salt)
		binary.BigEndian.PutUint32(blockIdxBuf[:], uint32(block))
		prf.Write(blockIdxBuf[:])
		u = prf.Sum(u[:0])
		copy(t, u)

		for n := 2; n <= iter; n++ {
			prf.Reset()
			prf.Write(u)
			u = prf.Sum(u[:0])
			for i := 0; i < hashLen; i++ {
				t[i] ^= u[i]
			}
		}
		dk = append(dk, t...)
	}
	return dk[:keyLen]
}

func escapeSCRAMUsername(u string) string {
	r := strings.NewReplacer("=", "=3D", ",", "=2C")
	return r.Replace(u)
}

func mongoSCRAMPasswordDigest(mechanism, username, password string) ([]byte, func() hash.Hash, int, error) {
	switch strings.ToUpper(strings.TrimSpace(mechanism)) {
	case MechSCRAMSHA256:
		// MongoDB SCRAM-SHA-256 feeds the UTF-8 password directly into PBKDF2-HMAC-SHA256.
		return []byte(password), sha256.New, sha256.Size, nil
	case MechSCRAMSHA1:
		// MongoDB SCRAM-SHA-1 feeds the 32-char lowercase hex MD5 of "<user>:mongo:<password>" into PBKDF2-HMAC-SHA1.
		sum := md5.Sum([]byte(username + ":mongo:" + password))
		return []byte(hex.EncodeToString(sum[:])), sha1.New, sha1.Size, nil
	default:
		return nil, nil, 0, fmt.Errorf("scram: unsupported mechanism %q", mechanism)
	}
}

func parseSCRAMAttributes(msg string) (map[string]string, error) {
	out := make(map[string]string)
	for _, part := range strings.Split(msg, ",") {
		if len(part) < 2 || part[1] != '=' {
			return nil, fmt.Errorf("scram: malformed attribute %q", part)
		}
		out[part[:1]] = part[2:]
	}
	return out, nil
}

func computeHMAC(h func() hash.Hash, key, data []byte) []byte {
	mac := hmac.New(h, key)
	mac.Write(data)
	return mac.Sum(nil)
}

// ComputeSCRAMClientFirst builds the RFC 5802 GS2-prefixed client-first-message and its bare body.
func ComputeSCRAMClientFirst(username, clientNonce string) (clientFirstMsg string, clientFirstBare string) {
	bare := "n=" + escapeSCRAMUsername(username) + ",r=" + clientNonce
	return "n,," + bare, bare
}

// ComputeSCRAMProof computes the RFC 5802 client-final-message (with ClientProof p=...) and ExpectedServerSignature
// for either SCRAM-SHA-256 or MongoDB's SCRAM-SHA-1.
func ComputeSCRAMProof(
	mechanism string,
	username string,
	password string,
	clientNonce string,
	clientFirstBare string,
	serverFirstMsg string,
) (clientFinalMsg string, expectedServerSig []byte, err error) {
	pwdBytes, hashFn, hashLen, err := mongoSCRAMPasswordDigest(mechanism, username, password)
	if err != nil {
		return "", nil, err
	}

	attrs, err := parseSCRAMAttributes(serverFirstMsg)
	if err != nil {
		return "", nil, err
	}
	if ext, hasM := attrs["m"]; hasM && ext != "" {
		return "", nil, errors.New("scram: unsupported mandatory server extension m=")
	}
	fullNonce := attrs["r"]
	if !strings.HasPrefix(fullNonce, clientNonce) || len(fullNonce) <= len(clientNonce) {
		return "", nil, errors.New("scram: server nonce does not extend client nonce")
	}
	saltB64 := attrs["s"]
	if saltB64 == "" {
		return "", nil, errors.New("scram: missing salt in server-first-message")
	}
	salt, err := base64.StdEncoding.DecodeString(saltB64)
	if err != nil {
		return "", nil, fmt.Errorf("scram: invalid base64 salt: %w", err)
	}
	iterStr := attrs["i"]
	iter, err := strconv.Atoi(iterStr)
	if err != nil || iter < 1 || iter > 1_000_000 {
		return "", nil, fmt.Errorf("scram: invalid iteration count %q", iterStr)
	}

	// "biws" == base64("n,,")
	clientFinalWithoutProof := "c=biws,r=" + fullNonce
	authMessage := []byte(clientFirstBare + "," + serverFirstMsg + "," + clientFinalWithoutProof)

	saltedPassword := pbkdf2Key(pwdBytes, salt, iter, hashLen, hashFn)
	clientKey := computeHMAC(hashFn, saltedPassword, []byte("Client Key"))

	hasher := hashFn()
	hasher.Write(clientKey)
	storedKey := hasher.Sum(nil)

	clientSignature := computeHMAC(hashFn, storedKey, authMessage)
	clientProof := make([]byte, len(clientKey))
	for i := range clientKey {
		clientProof[i] = clientKey[i] ^ clientSignature[i]
	}

	serverKey := computeHMAC(hashFn, saltedPassword, []byte("Server Key"))
	expectedServerSig = computeHMAC(hashFn, serverKey, authMessage)

	clientFinalMsg = clientFinalWithoutProof + ",p=" + base64.StdEncoding.EncodeToString(clientProof)
	return clientFinalMsg, expectedServerSig, nil
}

// authenticateSCRAM executes the MongoDB saslStart / saslContinue SCRAM handshake on an open WireConn.
func authenticateSCRAM(ctx context.Context, wc *WireConn, mechanism, username, password, authSource string) error {
	if authSource == "" {
		authSource = "admin"
	}

	var nonceBytes [24]byte
	if _, err := rand.Read(nonceBytes[:]); err != nil {
		return fmt.Errorf("scram: rand nonce: %w", err)
	}
	clientNonce := base64.StdEncoding.EncodeToString(nonceBytes[:])
	clientFirstMsg, clientFirstBare := ComputeSCRAMClientFirst(username, clientNonce)

	startCmd := BSONDoc{
		{Key: "saslStart", Value: int32(1)},
		{Key: "mechanism", Value: mechanism},
		{Key: "payload", Value: BSONBinary{Subtype: 0x00, Data: []byte(clientFirstMsg)}},
		{Key: "autoAuthorize", Value: int32(1)},
		{Key: "options", Value: BSONDoc{{Key: "skipEmptyExchange", Value: true}}},
	}
	startReply, err := wc.runCommandUnlocked(ctx, authSource, startCmd)
	if err != nil {
		return wrapAuthError(err)
	}

	convID, _ := startReply.Lookup("conversationId")
	serverFirstBytes, err := extractSASLPayload(startReply)
	if err != nil {
		return wrapAuthError(err)
	}

	clientFinalMsg, expectedServerSig, err := ComputeSCRAMProof(
		mechanism,
		username,
		password,
		clientNonce,
		clientFirstBare,
		string(serverFirstBytes),
	)
	if err != nil {
		return wrapAuthError(err)
	}

	contCmd := BSONDoc{
		{Key: "saslContinue", Value: int32(1)},
		{Key: "conversationId", Value: convID},
		{Key: "payload", Value: BSONBinary{Subtype: 0x00, Data: []byte(clientFinalMsg)}},
	}
	contReply, err := wc.runCommandUnlocked(ctx, authSource, contCmd)
	if err != nil {
		return wrapAuthError(err)
	}

	serverFinalBytes, err := extractSASLPayload(contReply)
	if err != nil {
		return wrapAuthError(err)
	}
	finalAttrs, err := parseSCRAMAttributes(string(serverFinalBytes))
	if err != nil {
		return wrapAuthError(err)
	}
	if serverErr := finalAttrs["e"]; serverErr != "" {
		return &MongoError{Code: "AUTHENTICATION_FAILED", Message: "scram server error: " + serverErr}
	}
	vB64 := finalAttrs["v"]
	gotSig, err := base64.StdEncoding.DecodeString(vB64)
	if err != nil || !hmac.Equal(gotSig, expectedServerSig) {
		return &MongoError{Code: "AUTHENTICATION_FAILED", Message: "scram server signature verification failed"}
	}

	// Complete final empty SASL round-trip if server did not honor skipEmptyExchange
	for steps := 0; !contReply.LookupBool("done") && steps < 3; steps++ {
		finishCmd := BSONDoc{
			{Key: "saslContinue", Value: int32(1)},
			{Key: "conversationId", Value: convID},
			{Key: "payload", Value: BSONBinary{Subtype: 0x00, Data: []byte{}}},
		}
		contReply, err = wc.runCommandUnlocked(ctx, authSource, finishCmd)
		if err != nil {
			return wrapAuthError(err)
		}
	}

	if !contReply.LookupBool("done") {
		return &MongoError{Code: "AUTHENTICATION_FAILED", Message: "scram conversation did not complete"}
	}
	return nil
}

func extractSASLPayload(reply BSONDoc) ([]byte, error) {
	v, ok := reply.Lookup("payload")
	if !ok || v == nil {
		return nil, errors.New("scram: missing payload in SASL response")
	}
	switch p := v.(type) {
	case BSONBinary:
		return p.Data, nil
	case []byte:
		return p, nil
	case string:
		return []byte(p), nil
	default:
		return nil, fmt.Errorf("scram: unexpected SASL payload type %T", v)
	}
}

func wrapAuthError(err error) error {
	var me *MongoError
	if errors.As(err, &me) {
		me.Code = "AUTHENTICATION_FAILED"
		return me
	}
	return &MongoError{
		Code:    "AUTHENTICATION_FAILED",
		Message: err.Error(),
	}
}
