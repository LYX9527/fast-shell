package kafkaplugin

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fastshell/plugins/internal/socks5dial"
	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kerr"
	"github.com/twmb/franz-go/pkg/kgo"
	"github.com/twmb/franz-go/pkg/kmsg"
	"github.com/twmb/franz-go/pkg/sasl/plain"
	"github.com/twmb/franz-go/pkg/sasl/scram"
	"io"
	"net"
	"os"
	"software.sslmate.com/src/go-pkcs12"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

type ConnConfig struct {
	Bootstrap      string
	Protocol       string
	Mechanism      string
	Username       string
	Password       string
	CAPEM          string
	PKCS12Path     string
	PKCS12Password string
	Socks5Proxy    string
	TLSServerName  string
	SchemaRegistry SchemaRegistryConfig
}

type ClientOptions struct {
	Brokers []string
	TLS     *tls.Config
	Opts    []kgo.Opt
}

func ExtractConnConfig(req *Request) (ConnConfig, error) {
	bootstrap, err := req.Field(0, 8192)
	if err != nil {
		return ConnConfig{}, err
	}
	protocol, err := req.Field(1, 16)
	if err != nil {
		return ConnConfig{}, err
	}
	mechanism, err := req.Field(2, 16)
	if err != nil {
		return ConnConfig{}, err
	}
	username, err := req.Field(3, 4096)
	if err != nil {
		return ConnConfig{}, err
	}
	password, err := req.Field(4, 4096)
	if err != nil {
		return ConnConfig{}, err
	}
	caPEM, err := req.Field(5, 256*1024)
	if err != nil {
		return ConnConfig{}, err
	}
	pkcs12Path, err := req.Field(6, 4096)
	if err != nil {
		return ConnConfig{}, err
	}
	srRaw, err := req.Field(7, 4096)
	if err != nil {
		return ConnConfig{}, err
	}
	// Parse Schema Registry lazily/tolerantly for non-schema ops if empty, or validate when non-empty
	var srCfg SchemaRegistryConfig
	if strings.TrimSpace(srRaw) != "" {
		if parsed, srErr := ParseSchemaRegistryField(srRaw, caPEM); srErr == nil {
			srCfg = parsed
		} else if req.Operation == "schema" {
			return ConnConfig{}, srErr
		}
	}
	socks5Env := strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_SOCKS5"))
	tlsSNIEnv := strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_TLS_SNI"))
	if srCfg.Socks5Proxy == "" && socks5Env != "" {
		srCfg.Socks5Proxy = socks5Env
	}
	return ConnConfig{
		Bootstrap:      bootstrap,
		Protocol:       protocol,
		Mechanism:      mechanism,
		Username:       username,
		Password:       password,
		CAPEM:          caPEM,
		PKCS12Path:     pkcs12Path,
		Socks5Proxy:    socks5Env,
		TLSServerName:  tlsSNIEnv,
		SchemaRegistry: srCfg,
	}, nil
}

func BuildClientOptions(req *Request, extraOpts ...kgo.Opt) (*ClientOptions, error) {
	cfg, err := ExtractConnConfig(req)
	if err != nil {
		return nil, err
	}
	return BuildClientOptionsFromConfig(cfg, extraOpts...)
}

func BuildClientOptionsFromConfig(cfg ConnConfig, extraOpts ...kgo.Opt) (*ClientOptions, error) {
	if len(cfg.Bootstrap) > 8192 || len(cfg.Protocol) > 16 || len(cfg.Mechanism) > 16 ||
		len(cfg.Username) > 4096 || len(cfg.Password) > 4096 || len(cfg.CAPEM) > 256*1024 ||
		len(cfg.PKCS12Path) > 4096 || len(cfg.PKCS12Password) > 4096 {
		return nil, Fail("LIMIT_EXCEEDED")
	}
	if strings.TrimSpace(cfg.Bootstrap) == "" || HasControls(cfg.Bootstrap) {
		return nil, Fail("INVALID_REQUEST")
	}
	var brokers []string
	for _, part := range strings.Split(cfg.Bootstrap, ",") {
		p := strings.TrimSpace(part)
		if p != "" {
			brokers = append(brokers, p)
		}
	}
	if len(brokers) == 0 {
		return nil, Fail("INVALID_REQUEST")
	}

	protocol := strings.ToUpper(strings.TrimSpace(cfg.Protocol))
	if protocol == "" {
		protocol = "PLAINTEXT"
	}
	mechanism := strings.ToUpper(strings.TrimSpace(cfg.Mechanism))

	useSSL := protocol == "SSL" || protocol == "SASL_SSL"
	useSASL := protocol == "SASL_PLAINTEXT" || protocol == "SASL_SSL"
	if !useSSL && !useSASL && protocol != "PLAINTEXT" {
		return nil, Fail("INVALID_SECURITY")
	}
	if (!useSSL && (cfg.CAPEM != "" || cfg.PKCS12Path != "")) ||
		(!useSASL && (mechanism != "" || cfg.Username != "" || (cfg.PKCS12Path == "" && cfg.Password != ""))) {
		return nil, Fail("INVALID_SECURITY")
	}

	opts := []kgo.Opt{
		kgo.SeedBrokers(brokers...),
		kgo.ClientID("fastshell-kafka"),
		kgo.DialTimeout(3500 * time.Millisecond),
		kgo.RequestTimeoutOverhead(4 * time.Second),
	}

	if useSASL {
		if cfg.Username == "" || HasControls(cfg.Username) || HasControls(cfg.Password) {
			return nil, Fail("INVALID_SECURITY")
		}
		switch mechanism {
		case "PLAIN":
			opts = append(opts, kgo.SASL(plain.Auth{User: cfg.Username, Pass: cfg.Password}.AsMechanism()))
		case "SCRAM-SHA-256":
			opts = append(opts, kgo.SASL(scram.Auth{User: cfg.Username, Pass: cfg.Password}.AsSha256Mechanism()))
		case "SCRAM-SHA-512":
			opts = append(opts, kgo.SASL(scram.Auth{User: cfg.Username, Pass: cfg.Password}.AsSha512Mechanism()))
		default:
			return nil, Fail("INVALID_SECURITY")
		}
	}

	socks5Proxy := strings.TrimSpace(cfg.Socks5Proxy)
	if socks5Proxy == "" {
		socks5Proxy = strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_SOCKS5"))
	}
	if socks5Proxy != "" {
		if len(socks5Proxy) > 1024 || HasControls(socks5Proxy) {
			return nil, Fail("INVALID_REQUEST")
		}
		if _, err := socks5dial.ParseProxySpec(socks5Proxy); err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
	}

	tlsSNIOverride := strings.TrimSpace(cfg.TLSServerName)
	if tlsSNIOverride == "" {
		tlsSNIOverride = strings.TrimSpace(os.Getenv("FASTSHELL_KAFKA_TLS_SNI"))
	}
	if len(tlsSNIOverride) > 1024 || HasControls(tlsSNIOverride) {
		return nil, Fail("INVALID_REQUEST")
	}

	var tlsCfg *tls.Config
	if useSSL {
		tlsCfg = &tls.Config{
			MinVersion: tls.VersionTLS12,
			ServerName: tlsSNIOverride,
		}
		if cfg.CAPEM != "" {
			pool := x509.NewCertPool()
			if !pool.AppendCertsFromPEM([]byte(cfg.CAPEM)) {
				return nil, Fail("TLS_FAILED")
			}
			tlsCfg.RootCAs = pool
		}
		if cfg.PKCS12Path != "" {
			p12Pass := cfg.PKCS12Password
			allowEmptyFallback := false
			if p12Pass == "" {
				p12Pass = cfg.Password
				allowEmptyFallback = useSASL && p12Pass != ""
			}
			cert, err := loadClientPKCS12(cfg.PKCS12Path, p12Pass)
			if err != nil && allowEmptyFallback {
				cert, err = loadClientPKCS12(cfg.PKCS12Path, "")
			}
			if err != nil {
				return nil, err
			}
			tlsCfg.Certificates = []tls.Certificate{cert}
		}
	}

	if socks5Proxy != "" {
		// Note: franz-go prohibits passing both kgo.Dialer and kgo.DialTLSConfig.
		// Using kgo.Dialer routes EVERY broker connection (bootstrap AND dynamically discovered
		// advertised.listeners Partition Leaders & Group Coordinators) through the SOCKS5 proxy,
		// and performs the TLS handshake with the target broker's real hostname (or tlsServerName override).
		baseTLS := tlsCfg
		opts = append(opts, kgo.Dialer(func(ctx context.Context, network, hostAddr string) (net.Conn, error) {
			dctx, cancel := context.WithTimeout(ctx, 3500*time.Millisecond)
			defer cancel()

			rawConn, err := socks5dial.DialContext(dctx, socks5Proxy, network, hostAddr)
			if err != nil {
				return nil, err
			}
			if baseTLS == nil {
				return rawConn, nil
			}

			cloned := baseTLS.Clone()
			if cloned.ServerName == "" {
				if h, _, splitErr := net.SplitHostPort(hostAddr); splitErr == nil && h != "" {
					cloned.ServerName = h
				} else if hostAddr != "" {
					cloned.ServerName = hostAddr
				}
			}
			tlsConn := tls.Client(rawConn, cloned)
			if err := tlsConn.HandshakeContext(dctx); err != nil {
				_ = rawConn.Close()
				return nil, err
			}
			return tlsConn, nil
		}))
	} else if useSSL {
		opts = append(opts, kgo.DialTLSConfig(tlsCfg))
	}

	opts = append(opts, extraOpts...)
	return &ClientOptions{Brokers: brokers, TLS: tlsCfg, Opts: opts}, nil
}

func loadClientPKCS12(path string, password string) (tls.Certificate, error) {
	f, err := openClientCertFile(path)
	if err != nil {
		return tls.Certificate{}, Fail("INVALID_CLIENT_CERT")
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > MiB {
		return tls.Certificate{}, Fail("INVALID_CLIENT_CERT")
	}
	raw, err := io.ReadAll(io.LimitReader(f, MiB+1))
	if err != nil || len(raw) > MiB {
		return tls.Certificate{}, Fail("INVALID_CLIENT_CERT")
	}
	defer func() {
		for i := range raw {
			raw[i] = 0
		}
	}()

	privKey, leaf, caCerts, err := pkcs12.DecodeChain(raw, password)
	if err != nil || privKey == nil || leaf == nil || len(caCerts) > 15 {
		return tls.Certificate{}, Fail("INVALID_CLIENT_CERT")
	}
	chain := make([][]byte, 0, 1+len(caCerts))
	chain = append(chain, leaf.Raw)
	for _, c := range caCerts {
		chain = append(chain, c.Raw)
	}
	return tls.Certificate{
		Certificate: chain,
		PrivateKey:  privKey,
		Leaf:        leaf,
	}, nil
}

func RunRequest(ctx context.Context, req *Request, writeStarted *atomic.Bool) ([]byte, error) {
	reply := &Reply{}
	if req.Operation == "schema" {
		if err := readSchemaRegistry(ctx, req, reply); err != nil {
			return nil, err
		}
		return reply.Finish(), nil
	}

	switch req.Operation {
	case "fetch", "receive":
		if err := runConsumer(ctx, req, reply); err != nil {
			return nil, err
		}
	case "produce":
		if err := runProducer(ctx, req, reply, writeStarted); err != nil {
			return nil, err
		}
	default:
		if err := runAdmin(ctx, req, reply, writeStarted); err != nil {
			return nil, err
		}
	}
	return reply.Finish(), nil
}

// ============================================================================
// Single-Line Mode Adapter (100% Backward Compatible with Existing CLI)
// ============================================================================

func runAdmin(ctx context.Context, req *Request, reply *Reply, writeStarted *atomic.Bool) error {
	retries := 2
	switch req.Operation {
	case "createTopic", "deleteTopic", "deleteGroup", "resetGroupOffsets", "alterTopicConfigs", "createPartitions":
		retries = 0
	}
	co, err := BuildClientOptions(req, kgo.RequestRetries(retries))
	if err != nil {
		return err
	}
	cl, err := kgo.NewClient(co.Opts...)
	if err != nil {
		return err
	}
	defer cl.Close()
	adm := kadm.NewClient(cl)

	actx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()

	switch req.Operation {
	case "health":
		res, err := execHealth(actx, adm)
		if err != nil {
			return err
		}
		if err := reply.RowStrings("health", res.ClusterID, res.ControllerID); err != nil {
			return err
		}
		for _, b := range res.Brokers {
			if err := reply.RowStrings("broker", b.NodeID, b.Host, b.Port, b.Rack); err != nil {
				return err
			}
		}
		return nil

	case "topics":
		topics, err := adm.ListTopicsWithInternal(actx)
		if err != nil {
			return err
		}
		items := make([]listingPair, 0, len(topics))
		for _, t := range topics {
			if t.Err != nil {
				continue
			}
			items = append(items, listingPair{name: t.Topic, detail: strconv.FormatBool(t.IsInternal)})
		}
		return writeBoundedListings(reply, "topic", items)

	case "topic":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		parts, err := execTopicPartitions(actx, adm, tRaw)
		if err != nil {
			return err
		}
		for _, p := range parts {
			if err := reply.RowStrings("partition",
				strconv.Itoa(int(p.Partition)),
				p.Leader,
				p.Replicas,
				p.ISR,
				strconv.FormatInt(p.StartOffset, 10),
				strconv.FormatInt(p.EndOffset, 10)); err != nil {
				return err
			}
		}
		return nil

	case "configs":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		cfgs, err := execTopicConfigs(actx, adm, tRaw)
		if err != nil {
			return err
		}
		for _, entry := range cfgs {
			if err := reply.RowStrings("config", entry.Key, entry.Value, entry.Source, strconv.FormatBool(entry.Sensitive)); err != nil {
				return err
			}
		}
		return nil

	case "groups":
		groups, err := adm.ListGroups(actx)
		if err != nil {
			return err
		}
		items := make([]listingPair, 0, len(groups))
		for _, g := range groups {
			items = append(items, listingPair{name: g.Group, detail: g.State})
		}
		return writeBoundedListings(reply, "group", items)

	case "group":
		gRaw, err := req.Arg(0, 512)
		if err != nil {
			return err
		}
		gd, err := execGroupDetail(actx, adm, gRaw)
		if err != nil {
			return err
		}
		for _, m := range gd.Members {
			if err := reply.RowStrings("member", m.MemberID, m.ClientID, m.ClientHost, m.Assigned); err != nil {
				return err
			}
		}
		for _, o := range gd.Offsets {
			if err := reply.RowStrings("offset", o.Topic, strconv.Itoa(int(o.Partition)), o.Committed, o.EndOffset, o.Lag); err != nil {
				return err
			}
		}
		return nil

	case "createTopic":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		tName, err := ValidateTopicName(tRaw)
		if err != nil {
			return err
		}
		pArg, err := req.Arg(1, 12)
		if err != nil {
			return err
		}
		parts, err := ParseNumber(pArg, 1, MaxPartitions)
		if err != nil {
			return err
		}
		rArg, err := req.Arg(2, 6)
		if err != nil {
			return err
		}
		repl, err := ParseNumber(rArg, 1, 32767)
		if err != nil {
			return err
		}
		writeStarted.Store(true)
		resp, err := adm.CreateTopic(actx, int32(parts), int16(repl), nil, tName)
		if err != nil {
			return err
		}
		return resp.Err

	case "deleteTopic":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		tName, err := ValidateTopicName(tRaw)
		if err != nil {
			return err
		}
		writeStarted.Store(true)
		resp, err := adm.DeleteTopic(actx, tName)
		if err != nil {
			return err
		}
		return resp.Err

	case "deleteGroup":
		gRaw, err := req.Arg(0, 512)
		if err != nil {
			return err
		}
		gID, err := ValidateGroupName(gRaw)
		if err != nil {
			return err
		}
		writeStarted.Store(true)
		resp, err := adm.DeleteGroup(actx, gID)
		if err != nil {
			return err
		}
		return resp.Err

	case "resetGroupOffsets":
		gRaw, err := req.Arg(0, 512)
		if err != nil {
			return err
		}
		tRaw, err := req.Arg(1, 249)
		if err != nil {
			return err
		}
		pCSV, err := req.Arg(2, MaxPartitions*12)
		if err != nil {
			return err
		}
		parts, err := ParsePartitionCSV(pCSV)
		if err != nil {
			return err
		}
		mode, err := req.Arg(3, 16)
		if err != nil {
			return err
		}
		var point int64
		switch mode {
		case "earliest", "latest":
			if req.ArgCount() >= 5 {
				valStr, err := req.Arg(4, 24)
				if err != nil {
					return err
				}
				if valStr != "" {
					return Fail("INVALID_REQUEST")
				}
			}
		case "offset", "time":
			if req.ArgCount() < 5 {
				return Fail("INVALID_REQUEST")
			}
			valStr, err := req.Arg(4, 24)
			if err != nil {
				return err
			}
			point, err = ParseNumber(valStr, 0, int64(1<<63-1))
			if err != nil {
				return err
			}
		default:
			return Fail("INVALID_REQUEST")
		}
		res, err := execResetGroupOffsets(actx, adm, gRaw, tRaw, parts, mode, point, writeStarted)
		if err != nil {
			return err
		}
		for _, item := range res.Partitions {
			if err := reply.RowStrings("offset",
				res.Topic,
				strconv.Itoa(int(item.Partition)),
				strconv.FormatInt(item.Offset, 10),
				strconv.FormatInt(item.EndOffset, 10),
				strconv.FormatInt(item.Lag, 10)); err != nil {
				return err
			}
		}
		return nil

	case "alterTopicConfigs":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		cfgJSON, err := req.Arg(1, 256*1024)
		if err != nil {
			return err
		}
		cfgs, err := ParseAlterTopicConfigsJSON(cfgJSON)
		if err != nil {
			return err
		}
		_, err = execAlterTopicConfigs(actx, adm, tRaw, cfgs, writeStarted)
		return err

	case "createPartitions":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		totalRaw, err := req.Arg(1, 12)
		if err != nil {
			return err
		}
		total, err := ParseNumber(totalRaw, 1, MaxPartitions)
		if err != nil {
			return err
		}
		_, err = execCreatePartitions(actx, adm, tRaw, int(total), writeStarted)
		return err

	default:
		return Fail("INVALID_REQUEST")
	}
}

func describeExistingTopic(ctx context.Context, adm *kadm.Client, topic string) (kadm.TopicDetail, error) {
	req := kmsg.NewPtrMetadataRequest()
	req.AllowAutoTopicCreation = false
	rt := kmsg.NewMetadataRequestTopic()
	rt.Topic = kmsg.StringPtr(topic)
	req.Topics = append(req.Topics, rt)

	tds, err := adm.ListTopics(ctx, topic)
	_ = req
	if err != nil {
		return kadm.TopicDetail{}, err
	}
	td, ok := tds[topic]
	if !ok {
		return kadm.TopicDetail{}, Fail("TOPIC_NOT_FOUND")
	}
	if td.Err != nil {
		if errors.Is(td.Err, kerr.UnknownTopicOrPartition) {
			return kadm.TopicDetail{}, Fail("TOPIC_NOT_FOUND")
		}
		return kadm.TopicDetail{}, td.Err
	}
	if len(td.Partitions) == 0 {
		return kadm.TopicDetail{}, Fail("TOPIC_NOT_FOUND")
	}
	return td, nil
}

func runProducer(ctx context.Context, req *Request, reply *Reply, writeStarted *atomic.Bool) error {
	tRaw, err := req.Arg(0, 249)
	if err != nil {
		return err
	}
	topic, err := ValidateTopicName(tRaw)
	if err != nil {
		return err
	}
	pRaw, err := req.Arg(1, 12)
	if err != nil {
		return err
	}
	partOpt, err := ParseOptionalPartition(pRaw)
	if err != nil {
		return err
	}
	kNullRaw, err := req.Arg(2, 5)
	if err != nil {
		return err
	}
	keyNull, err := ParseBool(kNullRaw)
	if err != nil {
		return err
	}
	vNullRaw, err := req.Arg(3, 5)
	if err != nil {
		return err
	}
	valNull, err := ParseBool(vNullRaw)
	if err != nil {
		return err
	}
	keyBytes, err := req.BytesArg(4)
	if err != nil {
		return err
	}
	valBytes, err := req.BytesArg(5)
	if err != nil {
		return err
	}
	if (keyNull && len(keyBytes) != 0) || (valNull && len(valBytes) != 0) {
		return Fail("INVALID_REQUEST")
	}

	var headers []kgo.RecordHeader
	if req.ArgCount() >= 7 {
		hdrJSON, err := req.Arg(6, MaxBytes)
		if err != nil {
			return err
		}
		headers, err = ParseHeadersJSON(hdrJSON)
		if err != nil {
			return err
		}
	}

	// Pre-flight check without auto-creating topics
	checkOpts, err := BuildClientOptions(req, kgo.RequestRetries(2))
	if err != nil {
		return err
	}
	checkClient, err := kgo.NewClient(checkOpts.Opts...)
	if err != nil {
		return err
	}
	pctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	td, err := describeExistingTopic(pctx, kadm.NewClient(checkClient), topic)
	checkClient.Close()
	if err != nil {
		return err
	}
	if partOpt != nil && int(*partOpt) >= len(td.Partitions) {
		return Fail("INVALID_REQUEST")
	}

	prodOpts := []kgo.Opt{
		kgo.RequiredAcks(kgo.AllISRAcks()),
		kgo.DisableIdempotentWrite(),
		kgo.RecordRetries(0),
		kgo.RequestRetries(0),
		kgo.ProducerBatchMaxBytes(int32(3*MaxBytes + 32*1024)),
		kgo.ProduceRequestTimeout(7 * time.Second),
	}
	if partOpt != nil {
		prodOpts = append(prodOpts, kgo.RecordPartitioner(kgo.ManualPartitioner()))
	}
	co, err := BuildClientOptions(req, prodOpts...)
	if err != nil {
		return err
	}
	cl, err := kgo.NewClient(co.Opts...)
	if err != nil {
		return err
	}
	defer cl.Close()

	rec := &kgo.Record{
		Topic:   topic,
		Headers: headers,
	}
	if partOpt != nil {
		rec.Partition = *partOpt
	}
	if !keyNull {
		rec.Key = keyBytes
	}
	if !valNull {
		rec.Value = valBytes
	}

	writeStarted.Store(true)
	res := cl.ProduceSync(pctx, rec)
	if err := res.FirstErr(); err != nil {
		return err
	}
	produced := res[0].Record
	return reply.RowStrings("produced",
		strconv.Itoa(int(produced.Partition)),
		strconv.FormatInt(produced.Offset, 10),
		strconv.FormatInt(produced.Timestamp.UnixMilli(), 10))
}

type listingPair struct {
	name   string
	detail string
}

func writeBoundedListings(reply *Reply, kind string, items []listingPair) error {
	sort.Slice(items, func(i, j int) bool {
		if items[i].name != items[j].name {
			return items[i].name < items[j].name
		}
		return items[i].detail < items[j].detail
	})
	limited := false
	maxListings := MaxRows - 1
	if len(items) > maxListings {
		items = items[:maxListings]
		limited = true
	}
	limitedReserve := EncodedRowSize("limited")
	for _, item := range items {
		if !reply.TryRow(limitedReserve, kind, []byte(item.name), []byte(item.detail)) {
			limited = true
			break
		}
	}
	if limited {
		return reply.RowStrings("limited")
	}
	return nil
}

func joinInt32s(nums []int32) string {
	parts := make([]string, len(nums))
	for i, n := range nums {
		parts[i] = strconv.Itoa(int(n))
	}
	return strings.Join(parts, ",")
}

func readSchemaRegistry(ctx context.Context, req *Request, reply *Reply) error {
	idRaw, err := req.Arg(0, 10)
	if err != nil {
		return err
	}
	id, err := ParseNumber(idRaw, 0, int64(1<<31-1))
	if err != nil {
		return err
	}
	caPEM, err := req.Field(5, 256*1024)
	if err != nil {
		return err
	}
	baseRaw, err := req.Field(7, 4096)
	if err != nil {
		return err
	}
	srCfg, err := ParseSchemaRegistryField(baseRaw, caPEM)
	if err != nil {
		return err
	}
	if !srCfg.Configured() {
		return Fail("REGISTRY_INVALID_URL")
	}
	cached, err := FetchCachedSchema(ctx, srCfg, id)
	if err != nil {
		return err
	}
	if !reply.TryRow(0, "schema", cached.RawJSON) {
		return Fail("LIMIT_EXCEEDED")
	}
	return nil
}
