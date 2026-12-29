package kafkaplugin

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"software.sslmate.com/src/go-pkcs12"
)

func strPtr(s string) *string { return &s }
func boolPtr(b bool) *bool    { return &b }

func TestReplayRecordValueNeverBecomesNullTombstone(t *testing.T) {
	// 1. DLQ replay when user edited message body: valueBase64 is nil/omitted, plaintext value is provided
	editedBody := `{"orderId":9001,"status":"RETRY"}`
	topic, part, keyBytes, keyNull, valBytes, valNull, hdrs, err := prepareReplayRecordPayload(replayRecordParams{
		TargetTopic: "orders.retry",
		KeyBase64:   nil,
		Key:         strPtr("order-9001"),
		ValueBase64: nil,
		Value:       strPtr(editedBody),
		Headers: []replayHeaderParam{
			{Key: "x-dlq-reason", Value: strPtr("timeout")},
			{Key: "x-trace-id", ValueUTF8: strPtr("trace-abc")},
		},
	})
	if err != nil {
		t.Fatalf("prepareReplayRecordPayload unexpected error: %v", err)
	}
	if topic != "orders.retry" || part != nil {
		t.Fatalf("unexpected topic=%q part=%v", topic, part)
	}
	if keyNull || string(keyBytes) != "order-9001" {
		t.Fatalf("expected non-null key 'order-9001', got keyNull=%v key=%q", keyNull, string(keyBytes))
	}
	if valNull {
		t.Fatalf("expected valNull=false when Value string is provided, got tombstone valNull=true")
	}
	if string(valBytes) != editedBody {
		t.Fatalf("expected value %q, got %q", editedBody, string(valBytes))
	}
	if len(hdrs) != 2 || string(hdrs[0].Value) != "timeout" || string(hdrs[1].Value) != "trace-abc" {
		t.Fatalf("unexpected headers: %+v", hdrs)
	}

	// 2. Empty string Value ("") must produce empty 0-byte payload, NOT a NULL tombstone
	_, _, _, _, emptyValBytes, emptyValNull, _, err := prepareReplayRecordPayload(replayRecordParams{
		Topic: "orders.retry",
		Value: strPtr(""),
	})
	if err != nil {
		t.Fatalf("empty string replay failed: %v", err)
	}
	if emptyValNull || len(emptyValBytes) != 0 {
		t.Fatalf("expected non-null empty value, got valNull=%v len=%d", emptyValNull, len(emptyValBytes))
	}

	// 3. Explicit tombstone (ValueNull=true or both ValueBase64 and Value nil) still works when intended
	_, _, _, _, _, tombNull1, _, err := prepareReplayRecordPayload(replayRecordParams{
		TargetTopic: "orders.retry",
		Value:       strPtr("ignored-when-explicit-null"),
		ValueNull:   boolPtr(true),
	})
	if err != nil || !tombNull1 {
		t.Fatalf("expected explicit ValueNull=true to produce tombstone, err=%v valNull=%v", err, tombNull1)
	}

	_, _, _, _, _, tombNull2, _, err := prepareReplayRecordPayload(replayRecordParams{
		TargetTopic: "orders.retry",
	})
	if err != nil || !tombNull2 {
		t.Fatalf("expected omitted Value & ValueBase64 to produce tombstone, err=%v valNull=%v", err, tombNull2)
	}
}

func encodeAvroString(s string) []byte {
	// Avro zig-zag varint length (len*2 for positive) followed by UTF-8 bytes
	u := uint64(len(s)) << 1
	var buf [10]byte
	n := binary.PutUvarint(buf[:], u)
	out := make([]byte, 0, n+len(s))
	out = append(out, buf[:n]...)
	out = append(out, s...)
	return out
}

func TestLocalSchemaAvscAndDecodeAliases(t *testing.T) {
	const avsc = `{
		"type": "record",
		"name": "PaymentEvent",
		"fields": [
			{"name": "paymentId", "type": "string"},
			{"name": "currency", "type": "string"}
		]
	}`

	// CompileLocalSchema must accept both "avro" and "avsc"
	for _, kind := range []string{"avro", "avsc", "AVSC"} {
		compiled, err := CompileLocalSchema(kind, avsc, "")
		if err != nil || compiled == nil || compiled.Avro == nil {
			t.Fatalf("CompileLocalSchema(%q) failed: err=%v compiled=%+v", kind, err, compiled)
		}
	}

	var avroPayload bytes.Buffer
	avroPayload.Write(encodeAvroString("pay_7788"))
	avroPayload.Write(encodeAvroString("CNY"))
	b64 := base64.StdEncoding.EncodeToString(avroPayload.Bytes())

	d := &Daemon{pool: NewClientPool(time.Minute)}
	defer d.pool.CloseAll()

	// Test desktop/Tauri alias keys: schemaKind="avsc", schemaText=...
	paramsAlias, _ := json.Marshal(map[string]any{
		"valueBase64": b64,
		"schemaKind":  "avsc",
		"schemaText":  avsc,
	})
	var ws atomic.Bool
	res, err := d.dispatch(context.Background(), DaemonRequest{
		ID:   "req-1",
		Op:   "decodePayload",
		Conn: DaemonConnParams{Bootstrap: "127.0.0.1:9092", Protocol: "PLAINTEXT"},
		Params: paramsAlias,
	}, &ws)
	if err != nil {
		t.Fatalf("decodePayload with schemaKind=avsc failed: %v", err)
	}
	resMap, ok := res.(map[string]any)
	if !ok {
		t.Fatalf("unexpected response type %T", res)
	}
	decodedJSON, _ := resMap["decodedJson"].(string)
	if !strings.Contains(decodedJSON, `"paymentId":"pay_7788"`) || !strings.Contains(decodedJSON, `"currency":"CNY"`) {
		t.Fatalf("unexpected Avro decodedJson: %s", decodedJSON)
	}

	// Test Protobuf decode with messageType alias
	const protoSchema = `
		syntax = "proto3";
		message Wrapper { string unused = 1; }
		message OrderMsg { string order_id = 1; int32 qty = 2; }
	`
	// Field 1 (string "ord-55"): tag 0x0a, len 6, "ord-55"; Field 2 (varint 3): tag 0x10, val 0x03
	protoWire := append([]byte{0x0a, 0x06}, []byte("ord-55")...)
	protoWire = append(protoWire, 0x10, 0x03)

	protoParams, _ := json.Marshal(map[string]any{
		"valueBase64": base64.StdEncoding.EncodeToString(protoWire),
		"schemaKind":  "proto",
		"schemaText":  protoSchema,
		"messageType": "OrderMsg",
	})
	resProto, err := d.dispatch(context.Background(), DaemonRequest{
		ID:     "req-2",
		Op:     "decodePayload",
		Conn:   DaemonConnParams{Bootstrap: "127.0.0.1:9092", Protocol: "PLAINTEXT"},
		Params: protoParams,
	}, &ws)
	if err != nil {
		t.Fatalf("decodePayload with proto & messageType failed: %v", err)
	}
	pMap := resProto.(map[string]any)
	pJSON, _ := pMap["decodedJson"].(string)
	if !strings.Contains(pJSON, `"order_id":"ord-55"`) || !strings.Contains(pJSON, `"qty":3`) {
		t.Fatalf("unexpected Protobuf decodedJson: %s", pJSON)
	}
}

func TestSearchRecordsKeywordLimitAliasesAndJSONContract(t *testing.T) {
	// Verify SearchRecordsResult emits both "matches" (Swift) and "records" (Rust/Tauri)
	v := "hello-trace-42"
	sr := SearchRecordsResult{
		Matches:      []ConsumedRecord{{Partition: 0, Offset: 9, Value: &v}},
		Records:      []ConsumedRecord{{Partition: 0, Offset: 9, Value: &v}},
		ScannedCount: 10,
		DurationMs:   5,
	}
	raw, err := json.Marshal(sr)
	if err != nil {
		t.Fatalf("marshal SearchRecordsResult: %v", err)
	}
	var parsed map[string]any
	if err := json.Unmarshal(raw, &parsed); err != nil {
		t.Fatalf("unmarshal SearchRecordsResult: %v", err)
	}
	for _, field := range []string{"matches", "records"} {
		arr, ok := parsed[field].([]any)
		if !ok || len(arr) != 1 {
			t.Fatalf("expected %q array of length 1, got %v", field, parsed[field])
		}
	}

	// Verify searchRecords parameter decoding accepts keyword/limit/schemaKind/schemaText
	d := &Daemon{pool: NewClientPool(time.Minute)}
	defer d.pool.CloseAll()

	// Invalid regex with keyword alias proves keyword was bound to Query and compiled!
	badRegexParams, _ := json.Marshal(map[string]any{
		"topic":      "events",
		"keyword":    "[unclosed-regex",
		"regex":      true,
		"limit":      250,
		"schemaKind": "avsc",
		"schemaText": `{"type":"string"}`,
	})
	var ws atomic.Bool
	_, err = d.dispatch(context.Background(), DaemonRequest{
		ID:     "req-search",
		Op:     "searchRecords",
		Conn:   DaemonConnParams{Bootstrap: "127.0.0.1:9092", Protocol: "PLAINTEXT"},
		Params: badRegexParams,
	}, &ws)
	if err == nil || err.Error() != "INVALID_REQUEST" {
		t.Fatalf("expected INVALID_REQUEST from invalid regex in keyword alias, got %v", err)
	}
}

func generateTestPKCS12File(t *testing.T, password string) string {
	t.Helper()
	priv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("rsa.GenerateKey: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(101),
		Subject:      pkix.Name{CommonName: "kafka-client"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatalf("x509.CreateCertificate: %v", err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatalf("x509.ParseCertificate: %v", err)
	}
	pfxBytes, err := pkcs12.Legacy.Encode(priv, cert, nil, password)
	if err != nil {
		t.Fatalf("pkcs12.Encode: %v", err)
	}
	p12Path := filepath.Join(t.TempDir(), "client.p12")
	if err := os.WriteFile(p12Path, pfxBytes, 0o600); err != nil {
		t.Fatalf("write p12: %v", err)
	}
	return p12Path
}

func TestSASLSSLWithPKCS12ClientCertAllowed(t *testing.T) {
	// Case 1: SASL_SSL + passwordless PKCS#12 while cfg.Password holds SASL SCRAM secret
	emptyPassP12 := generateTestPKCS12File(t, "")
	co1, err := BuildClientOptionsFromConfig(ConnConfig{
		Bootstrap:  "kafka.internal:9093",
		Protocol:   "SASL_SSL",
		Mechanism:  "SCRAM-SHA-256",
		Username:   "svc-order",
		Password:   "sasl-scram-secret",
		PKCS12Path: emptyPassP12,
	})
	if err != nil {
		t.Fatalf("expected SASL_SSL + passwordless PKCS12 to succeed, got error: %v", err)
	}
	if co1.TLS == nil || len(co1.TLS.Certificates) != 1 {
		t.Fatalf("expected 1 loaded client certificate in TLS config, got %+v", co1.TLS)
	}

	// Case 2: SASL_SSL + encrypted PKCS#12 with dedicated PKCS12Password
	protectedP12 := generateTestPKCS12File(t, "p12-passphrase")
	co2, err := BuildClientOptionsFromConfig(ConnConfig{
		Bootstrap:      "kafka.internal:9093",
		Protocol:       "SASL_SSL",
		Mechanism:      "PLAIN",
		Username:       "svc-order",
		Password:       "sasl-plain-secret",
		PKCS12Path:     protectedP12,
		PKCS12Password: "p12-passphrase",
	})
	if err != nil {
		t.Fatalf("expected SASL_SSL + dedicated PKCS12Password to succeed, got error: %v", err)
	}
	if co2.TLS == nil || len(co2.TLS.Certificates) != 1 {
		t.Fatalf("expected 1 loaded client certificate in TLS config, got %+v", co2.TLS)
	}

	// Case 3: SASL_PLAINTEXT + PKCS#12 must still be rejected
	_, err = BuildClientOptionsFromConfig(ConnConfig{
		Bootstrap:  "kafka.internal:9092",
		Protocol:   "SASL_PLAINTEXT",
		Mechanism:  "PLAIN",
		Username:   "svc-order",
		Password:   "secret",
		PKCS12Path: emptyPassP12,
	})
	if err == nil || err.Error() != "INVALID_SECURITY" {
		t.Fatalf("expected INVALID_SECURITY for SASL_PLAINTEXT + PKCS12, got %v", err)
	}
}
