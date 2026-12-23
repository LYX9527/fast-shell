package kafkaplugin

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kerr"
	"github.com/twmb/franz-go/pkg/kgo"
	"github.com/twmb/franz-go/pkg/kmsg"
	"github.com/twmb/franz-go/pkg/sasl/plain"
	"github.com/twmb/franz-go/pkg/sasl/scram"
	"software.sslmate.com/src/go-pkcs12"
)

type ClientOptions struct {
	Brokers []string
	TLS     *tls.Config
	Opts    []kgo.Opt
}

func BuildClientOptions(req *Request, extraOpts ...kgo.Opt) (*ClientOptions, error) {
	bootstrap, err := req.Field(0, 8192)
	if err != nil {
		return nil, err
	}
	protocol, err := req.Field(1, 16)
	if err != nil {
		return nil, err
	}
	mechanism, err := req.Field(2, 16)
	if err != nil {
		return nil, err
	}
	username, err := req.Field(3, 4096)
	if err != nil {
		return nil, err
	}
	password, err := req.Field(4, 4096)
	if err != nil {
		return nil, err
	}
	caPEM, err := req.Field(5, 256*1024)
	if err != nil {
		return nil, err
	}
	pkcs12Path, err := req.Field(6, 4096)
	if err != nil {
		return nil, err
	}

	if strings.TrimSpace(bootstrap) == "" || HasControls(bootstrap) {
		return nil, Fail("INVALID_REQUEST")
	}
	var brokers []string
	for _, part := range strings.Split(bootstrap, ",") {
		p := strings.TrimSpace(part)
		if p != "" {
			brokers = append(brokers, p)
		}
	}
	if len(brokers) == 0 {
		return nil, Fail("INVALID_REQUEST")
	}

	useSSL := protocol == "SSL" || protocol == "SASL_SSL"
	useSASL := protocol == "SASL_PLAINTEXT" || protocol == "SASL_SSL"
	if !useSSL && !useSASL && protocol != "PLAINTEXT" {
		return nil, Fail("INVALID_SECURITY")
	}
	if (!useSSL && (caPEM != "" || pkcs12Path != "")) ||
		(useSASL && pkcs12Path != "") ||
		(!useSASL && (mechanism != "" || username != "" || (pkcs12Path == "" && password != ""))) {
		return nil, Fail("INVALID_SECURITY")
	}

	opts := []kgo.Opt{
		kgo.SeedBrokers(brokers...),
		kgo.ClientID("fastshell-kafka"),
		kgo.DialTimeout(3500 * time.Millisecond),
		kgo.RequestTimeoutOverhead(4 * time.Second),
	}

	if useSASL {
		if username == "" || HasControls(username) || HasControls(password) {
			return nil, Fail("INVALID_SECURITY")
		}
		switch mechanism {
		case "PLAIN":
			opts = append(opts, kgo.SASL(plain.Auth{User: username, Pass: password}.AsMechanism()))
		case "SCRAM-SHA-256":
			opts = append(opts, kgo.SASL(scram.Auth{User: username, Pass: password}.AsSha256Mechanism()))
		case "SCRAM-SHA-512":
			opts = append(opts, kgo.SASL(scram.Auth{User: username, Pass: password}.AsSha512Mechanism()))
		default:
			return nil, Fail("INVALID_SECURITY")
		}
	}

	var tlsCfg *tls.Config
	if useSSL {
		tlsCfg = &tls.Config{
			MinVersion: tls.VersionTLS12,
		}
		if caPEM != "" {
			pool := x509.NewCertPool()
			if !pool.AppendCertsFromPEM([]byte(caPEM)) {
				return nil, Fail("TLS_FAILED")
			}
			tlsCfg.RootCAs = pool
		}
		if pkcs12Path != "" {
			cert, err := loadClientPKCS12(pkcs12Path, password)
			if err != nil {
				return nil, err
			}
			tlsCfg.Certificates = []tls.Certificate{cert}
		}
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

func runAdmin(ctx context.Context, req *Request, reply *Reply, writeStarted *atomic.Bool) error {
	retries := 2
	switch req.Operation {
	case "createTopic", "deleteTopic", "deleteGroup":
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
		meta, err := adm.BrokerMetadata(actx)
		if err != nil {
			return err
		}
		ctrl := ""
		if meta.Controller >= 0 {
			ctrl = strconv.Itoa(int(meta.Controller))
		}
		if err := reply.RowStrings("health", meta.Cluster, ctrl); err != nil {
			return err
		}
		if err := CheckSize(len(meta.Brokers), MaxRows-1); err != nil {
			return err
		}
		for _, b := range meta.Brokers {
			nodeID := ""
			if b.NodeID >= 0 {
				nodeID = strconv.Itoa(int(b.NodeID))
			}
			rack := ""
			if b.Rack != nil {
				rack = *b.Rack
			}
			if err := reply.RowStrings("broker", nodeID, b.Host, strconv.Itoa(int(b.Port)), rack); err != nil {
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
		tName, err := ValidateTopicName(tRaw)
		if err != nil {
			return err
		}
		td, err := describeExistingTopic(actx, adm, tName)
		if err != nil {
			return err
		}
		if err := CheckSize(len(td.Partitions), MaxPartitions); err != nil {
			return err
		}
		starts, err := adm.ListStartOffsets(actx, tName)
		if err != nil {
			return err
		}
		if err := starts.Error(); err != nil {
			return err
		}
		ends, err := adm.ListEndOffsets(actx, tName)
		if err != nil {
			return err
		}
		if err := ends.Error(); err != nil {
			return err
		}
		parts := td.Partitions.Sorted()
		for _, p := range parts {
			if p.Err != nil {
				return p.Err
			}
			leader := ""
			if p.Leader >= 0 {
				leader = strconv.Itoa(int(p.Leader))
			}
			st, _ := starts.Lookup(tName, p.Partition)
			en, _ := ends.Lookup(tName, p.Partition)
			if err := reply.RowStrings("partition",
				strconv.Itoa(int(p.Partition)),
				leader,
				joinInt32s(p.Replicas),
				joinInt32s(p.ISR),
				strconv.FormatInt(st.Offset, 10),
				strconv.FormatInt(en.Offset, 10)); err != nil {
				return err
			}
		}
		return nil

	case "configs":
		tRaw, err := req.Arg(0, 249)
		if err != nil {
			return err
		}
		tName, err := ValidateTopicName(tRaw)
		if err != nil {
			return err
		}
		res, err := adm.DescribeTopicConfigs(actx, tName)
		if err != nil {
			return err
		}
		rc, err := res.On(tName, nil)
		if err != nil {
			return err
		}
		if rc.Err != nil {
			return rc.Err
		}
		if err := CheckSize(len(rc.Configs), MaxRows); err != nil {
			return err
		}
		for _, entry := range rc.Configs {
			val := ""
			if !entry.Sensitive && entry.Value != nil {
				val = *entry.Value
			}
			if err := reply.RowStrings("config", entry.Key, val, entry.Source.String(), strconv.FormatBool(entry.Sensitive)); err != nil {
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
		gID, err := ValidateGroupName(gRaw)
		if err != nil {
			return err
		}
		descMap, err := adm.DescribeGroups(actx, gID)
		if err != nil {
			return err
		}
		dg, ok := descMap[gID]
		if !ok {
			return Fail("GROUP_NOT_FOUND")
		}
		if dg.Err != nil {
			return dg.Err
		}
		if dg.State == "Dead" {
			return Fail("GROUP_NOT_FOUND")
		}

		committedResp, err := adm.FetchOffsets(actx, gID)
		if err != nil {
			return err
		}
		if err := committedResp.Error(); err != nil {
			return err
		}

		type tpKey struct {
			topic string
			part  int32
		}
		allParts := make(map[tpKey]bool)
		committed := make(map[tpKey]int64)
		committedResp.Each(func(o kadm.OffsetResponse) {
			if o.Err == nil && o.Offset.At >= 0 {
				k := tpKey{topic: o.Topic, part: o.Partition}
				allParts[k] = true
				committed[k] = o.Offset.At
			}
		})
		if err := CheckSize(len(committed), MaxPartitions); err != nil {
			return err
		}
		if err := CheckSize(len(dg.Members), MaxRows); err != nil {
			return err
		}

		for _, m := range dg.Members {
			var assignedNames []string
			if consAssign, ok := m.Assigned.AsConsumer(); ok {
				for _, t := range consAssign.Topics {
					for _, p := range t.Partitions {
						allParts[tpKey{topic: t.Topic, part: p}] = true
						assignedNames = append(assignedNames, t.Topic+":"+strconv.Itoa(int(p)))
					}
				}
			}
			if err := CheckSize(len(assignedNames), MaxPartitions); err != nil {
				return err
			}
			if err := CheckSize(len(allParts), MaxPartitions); err != nil {
				return err
			}
			sort.Strings(assignedNames)
			if err := reply.RowStrings("member", m.MemberID, m.ClientID, strings.TrimPrefix(m.ClientHost, "/"), strings.Join(assignedNames, ",")); err != nil {
				return err
			}
		}

		var orderedParts []tpKey
		topicSet := make(map[string]bool)
		for k := range allParts {
			orderedParts = append(orderedParts, k)
			topicSet[k.topic] = true
		}
		sort.Slice(orderedParts, func(i, j int) bool {
			if orderedParts[i].topic != orderedParts[j].topic {
				return orderedParts[i].topic < orderedParts[j].topic
			}
			return orderedParts[i].part < orderedParts[j].part
		})

		endOffsets := make(map[tpKey]int64)
		if len(topicSet) > 0 {
			var topicNames []string
			for t := range topicSet {
				topicNames = append(topicNames, t)
			}
			if ends, err := adm.ListEndOffsets(actx, topicNames...); err == nil {
				ends.Each(func(o kadm.ListedOffset) {
					if o.Err == nil && o.Offset >= 0 {
						endOffsets[tpKey{topic: o.Topic, part: o.Partition}] = o.Offset
					}
				})
			}
		}

		for _, k := range orderedParts {
			cStr := ""
			cVal, hasC := committed[k]
			if hasC {
				cStr = strconv.FormatInt(cVal, 10)
			}
			eStr := ""
			eVal, hasE := endOffsets[k]
			if hasE {
				eStr = strconv.FormatInt(eVal, 10)
			}
			lagStr := ""
			if hasC && hasE {
				lag := eVal - cVal
				if lag < 0 {
					lag = 0
				}
				lagStr = strconv.FormatInt(lag, 10)
			}
			if err := reply.RowStrings("offset", k.topic, strconv.Itoa(int(k.part)), cStr, eStr, lagStr); err != nil {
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

	default:
		return Fail("INVALID_REQUEST")
	}
}

func describeExistingTopic(ctx context.Context, adm *kadm.Client, topic string) (kadm.TopicDetail, error) {
	// Use low-level Metadata request with AllowAutoTopicCreation=false so inspecting or pre-checking never auto-creates a topic!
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
		kgo.ProducerBatchMaxBytes(int32(2*MaxBytes + 16*1024)),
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

	rec := &kgo.Record{Topic: topic}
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
	baseRaw, err := req.Field(7, 4096)
	if err != nil {
		return err
	}
	endpoint, err := validateSchemaEndpoint(baseRaw, id)
	if err != nil {
		return err
	}

	transport := &http.Transport{
		Proxy: nil,
		DialContext: (&net.Dialer{
			Timeout: 3 * time.Second,
		}).DialContext,
		TLSHandshakeTimeout: 3 * time.Second,
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   5 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	hctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	httpReq, err := http.NewRequestWithContext(hctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return Fail("REGISTRY_INVALID_URL")
	}
	httpReq.Header.Set("Accept", "application/vnd.schemaregistry.v1+json, application/json")

	resp, err := client.Do(httpReq)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return Fail("TIMEOUT")
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return Fail("TIMEOUT")
		}
		return Fail("REGISTRY_FAILED")
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotFound {
		return Fail("REGISTRY_NOT_FOUND")
	}
	if resp.StatusCode != http.StatusOK {
		return Fail("REGISTRY_FAILED")
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, MiB+1))
	if err != nil {
		return Fail("REGISTRY_FAILED")
	}
	if len(body) > MiB {
		return Fail("LIMIT_EXCEEDED")
	}
	jsonText, err := StrictUTF8(body)
	if err != nil {
		return Fail("REGISTRY_FAILED")
	}
	trimmed := strings.TrimSpace(jsonText)
	if !strings.HasPrefix(trimmed, "{") || !strings.HasSuffix(trimmed, "}") {
		return Fail("REGISTRY_FAILED")
	}
	if !reply.TryRow(0, "schema", body) {
		return Fail("LIMIT_EXCEEDED")
	}
	return nil
}

func validateSchemaEndpoint(input string, id int64) (string, error) {
	if strings.TrimSpace(input) == "" || HasControls(input) {
		return "", Fail("REGISTRY_INVALID_URL")
	}
	u, err := url.Parse(input)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", Fail("REGISTRY_INVALID_URL")
	}
	host := u.Hostname()
	if portStr := u.Port(); portStr != "" {
		p, err := strconv.Atoi(portStr)
		if err != nil || p <= 0 || p > 65535 {
			return "", Fail("REGISTRY_INVALID_URL")
		}
	}
	isHTTPS := strings.EqualFold(u.Scheme, "https")
	isLoopback := strings.EqualFold(u.Scheme, "http") && (host == "127.0.0.1" || host == "::1")
	if !isHTTPS && !isLoopback {
		return "", Fail("REGISTRY_INVALID_URL")
	}
	base := strings.TrimRight(u.String(), "/")
	return base + "/schemas/ids/" + strconv.FormatInt(id, 10), nil
}
