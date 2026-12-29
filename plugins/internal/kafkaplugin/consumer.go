package kafkaplugin

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

type partitionSpan struct {
	partition int32
	first     int64
	next      int64
	end       int64
}

type ConsumerQueryParams struct {
	Receive      bool
	Topic        string
	Partition    *int32
	Mode         string // "earliest" | "latest" | "offset" | "time"
	Point        int64
	Limit        int
	Cursors      map[int32]int64
	DecodeFormat string // "" / "auto" | "protobuf" | "none"
	LocalSchema  *CompiledLocalSchema
}

type ConsumedRecord struct {
	Partition         int32              `json:"partition"`
	Offset            int64              `json:"offset"`
	TimestampMs       int64              `json:"timestampMs"`
	Key               *string            `json:"key"`
	Value             *string            `json:"value"`
	KeyBase64         *string            `json:"keyBase64,omitempty"`
	ValueBase64       *string            `json:"valueBase64,omitempty"`
	KeyNull           bool               `json:"keyNull"`
	ValueNull         bool               `json:"valueNull"`
	Compression       string             `json:"compression,omitempty"`
	DecompressedValue string             `json:"decompressedValue,omitempty"`
	HeadersSummary    string             `json:"headersSummary"`
	Headers           []RecordHeaderItem `json:"headers"`
	DecodedJSON       string             `json:"decodedJson,omitempty"`
	SchemaID          *int64             `json:"schemaId,omitempty"`
	SchemaFormat      string             `json:"schemaFormat,omitempty"`

	rawKey []byte
	rawVal []byte
}

type ConsumerQueryResult struct {
	Records   []ConsumedRecord `json:"records"`
	Cursors   map[int32]int64  `json:"cursors,omitempty"`
	CursorCSV string           `json:"cursorCsv,omitempty"`
	spans     []*partitionSpan
}

func runConsumer(ctx context.Context, req *Request, reply *Reply) error {
	receive := req.Operation == "receive"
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
	selected, err := ParseOptionalPartition(pRaw)
	if err != nil {
		return err
	}
	mode, err := req.Arg(2, 8)
	if err != nil {
		return err
	}
	posStr, err := req.Arg(3, 20)
	if err != nil {
		return err
	}
	var point int64
	switch mode {
	case "earliest", "latest":
		if posStr != "" {
			return Fail("INVALID_REQUEST")
		}
	case "time", "offset":
		point, err = ParseNumber(posStr, 0, int64(1<<63-1))
		if err != nil {
			return err
		}
	default:
		return Fail("INVALID_REQUEST")
	}
	limRaw, err := req.Arg(4, 6)
	if err != nil {
		return err
	}
	limit64, err := ParseNumber(limRaw, 1, MaxFetch)
	if err != nil {
		return err
	}
	limit := int(limit64)

	var cursors map[int32]int64
	decodeFormat := "auto"
	if receive {
		cRaw, err := req.Arg(5, MaxPartitions*31)
		if err != nil {
			return err
		}
		cursors, err = parseCursors(cRaw, selected)
		if err != nil {
			return err
		}
		if req.ArgCount() >= 7 {
			df, err := req.Arg(6, 16)
			if err != nil {
				return err
			}
			decodeFormat = df
		}
	} else if req.ArgCount() >= 6 {
		df, err := req.Arg(5, 16)
		if err != nil {
			return err
		}
		decodeFormat = df
	}

	cfg, err := ExtractConnConfig(req)
	if err != nil {
		return err
	}

	params := ConsumerQueryParams{
		Receive:      receive,
		Topic:        topic,
		Partition:    selected,
		Mode:         mode,
		Point:        point,
		Limit:        limit,
		Cursors:      cursors,
		DecodeFormat: decodeFormat,
	}

	var cursorReserve int64
	var emittedBytes int64
	res, err := ExecuteConsumerQuery(
		ctx,
		cfg,
		params,
		func() (*kgo.Client, func(), error) {
			metaOpts, err := BuildClientOptionsFromConfig(cfg, kgo.RequestRetries(2))
			if err != nil {
				return nil, nil, err
			}
			cl, err := kgo.NewClient(metaOpts.Opts...)
			if err != nil {
				return nil, nil, err
			}
			return cl, cl.Close, nil
		},
		func(assign map[int32]kgo.Offset) (*kgo.Client, func(), error) {
			fetchOpts, err := BuildClientOptionsFromConfig(cfg,
				kgo.ConsumePartitions(map[string]map[int32]kgo.Offset{topic: assign}),
				kgo.FetchIsolationLevel(kgo.ReadCommitted()),
				kgo.FetchMaxBytes(4*MiB),
				kgo.FetchMaxPartitionBytes(2*MiB),
			)
			if err != nil {
				return nil, nil, err
			}
			cl, err := kgo.NewClient(fetchOpts.Opts...)
			if err != nil {
				return nil, nil, err
			}
			return cl, cl.Close, nil
		},
		func(spanCount int) {
			if receive {
				cursorReserve = int64(spanCount) * EncodedRowSize("cursor", []byte("2147483647"), []byte("9223372036854775807"))
			}
		},
		func(rec ConsumedRecord) bool {
			hdrJSON, _ := json.Marshal(rec.Headers)
			schemaIDStr := ""
			if rec.SchemaID != nil {
				schemaIDStr = strconv.FormatInt(*rec.SchemaID, 10)
			}
			rowCost := EncodedRowSize("record",
				[]byte(strconv.Itoa(int(rec.Partition))),
				[]byte(strconv.FormatInt(rec.Offset, 10)),
				[]byte(strconv.FormatInt(rec.TimestampMs, 10)),
				rec.rawKey,
				rec.rawVal,
				[]byte(strconv.FormatBool(rec.KeyNull)),
				[]byte(strconv.FormatBool(rec.ValueNull)),
				[]byte(rec.HeadersSummary),
				hdrJSON,
				[]byte(rec.DecodedJSON),
				[]byte(schemaIDStr),
				[]byte(rec.SchemaFormat),
			)
			if emittedBytes+rowCost+cursorReserve+3 > MaxOutput {
				return false
			}
			emittedBytes += rowCost
			return true
		},
	)
	if err != nil {
		return err
	}

	for _, rec := range res.Records {
		hdrJSON, _ := json.Marshal(rec.Headers)
		schemaIDStr := ""
		if rec.SchemaID != nil {
			schemaIDStr = strconv.FormatInt(*rec.SchemaID, 10)
		}
		if !reply.TryRow(cursorReserve, "record",
			[]byte(strconv.Itoa(int(rec.Partition))),
			[]byte(strconv.FormatInt(rec.Offset, 10)),
			[]byte(strconv.FormatInt(rec.TimestampMs, 10)),
			rec.rawKey,
			rec.rawVal,
			[]byte(strconv.FormatBool(rec.KeyNull)),
			[]byte(strconv.FormatBool(rec.ValueNull)),
			[]byte(rec.HeadersSummary),
			hdrJSON,
			[]byte(rec.DecodedJSON),
			[]byte(schemaIDStr),
			[]byte(rec.SchemaFormat),
		) {
			break
		}
	}

	if receive {
		for _, sp := range res.spans {
			if err := reply.RowStrings("cursor", strconv.Itoa(int(sp.partition)), strconv.FormatInt(sp.next, 10)); err != nil {
				return err
			}
		}
	}
	return nil
}

func ExecuteConsumerQuery(
	ctx context.Context,
	cfg ConnConfig,
	params ConsumerQueryParams,
	acquireAdmin func() (*kgo.Client, func(), error),
	acquireConsumer func(assign map[int32]kgo.Offset) (*kgo.Client, func(), error),
	onSpansReady func(spanCount int),
	canAcceptRecord func(rec ConsumedRecord) bool,
) (*ConsumerQueryResult, error) {
	topic, err := ValidateTopicName(params.Topic)
	if err != nil {
		return nil, err
	}
	if params.Limit < 1 || params.Limit > MaxFetch {
		return nil, Fail("INVALID_REQUEST")
	}
	switch params.Mode {
	case "earliest", "latest", "offset", "time":
	default:
		return nil, Fail("INVALID_REQUEST")
	}

	metaClient, releaseAdmin, err := acquireAdmin()
	if err != nil {
		return nil, err
	}
	defer releaseAdmin()
	adm := kadm.NewClient(metaClient)

	actx, acancel := context.WithTimeout(ctx, 6*time.Second)
	defer acancel()

	td, err := describeExistingTopic(actx, adm, topic)
	if err != nil {
		return nil, err
	}

	var partIDs []int32
	partSet := make(map[int32]bool)
	for _, p := range td.Partitions {
		if params.Partition == nil || p.Partition == *params.Partition {
			partIDs = append(partIDs, p.Partition)
			partSet[p.Partition] = true
		}
	}
	if len(partIDs) == 0 {
		return nil, Fail("TOPIC_NOT_FOUND")
	}
	if err := CheckSize(len(partIDs), MaxPartitions); err != nil {
		return nil, err
	}
	for cp := range params.Cursors {
		if !partSet[cp] {
			return nil, Fail("OFFSET_OUT_OF_RANGE")
		}
	}
	sort.Slice(partIDs, func(i, j int) bool { return partIDs[i] < partIDs[j] })

	starts, err := adm.ListStartOffsets(actx, topic)
	if err != nil {
		return nil, err
	}
	if err := starts.Error(); err != nil {
		return nil, err
	}
	ends, err := adm.ListCommittedOffsets(actx, topic)
	if err != nil {
		return nil, err
	}
	if err := ends.Error(); err != nil {
		return nil, err
	}

	var timeOffsets kadm.ListedOffsets
	if params.Mode == "time" {
		needTime := false
		for _, id := range partIDs {
			if _, has := params.Cursors[id]; !has {
				needTime = true
				break
			}
		}
		if needTime {
			timeOffsets, err = adm.ListOffsetsAfterMilli(actx, params.Point, topic)
			if err != nil {
				return nil, err
			}
			if err := timeOffsets.Error(); err != nil {
				return nil, err
			}
		}
	}

	spans := make([]*partitionSpan, 0, len(partIDs))
	spanByPart := make(map[int32]*partitionSpan, len(partIDs))
	for _, id := range partIDs {
		st, _ := starts.Lookup(topic, id)
		en, _ := ends.Lookup(topic, id)
		sp := &partitionSpan{
			partition: id,
			first:     st.Offset,
			end:       en.Offset,
		}
		if cur, has := params.Cursors[id]; has {
			if cur < sp.first || cur > sp.end {
				return nil, Fail("OFFSET_OUT_OF_RANGE")
			}
			sp.next = cur
		} else {
			var desired int64
			switch params.Mode {
			case "latest":
				desired = sp.end
			case "offset":
				desired = params.Point
			case "time":
				to, ok := timeOffsets.Lookup(topic, id)
				if !ok || to.Offset < 0 {
					desired = sp.end
				} else {
					desired = to.Offset
				}
			default:
				desired = sp.first
			}
			if params.Receive {
				if sp.first > sp.end || (params.Mode == "offset" && desired > sp.end) {
					return nil, Fail("OFFSET_OUT_OF_RANGE")
				}
				if desired > sp.end {
					desired = sp.end
				}
			}
			if desired < sp.first {
				desired = sp.first
			}
			sp.next = desired
		}
		spans = append(spans, sp)
		spanByPart[id] = sp
	}

	if onSpansReady != nil {
		onSpansReady(len(spans))
	}

	if !params.Receive && params.Mode == "latest" {
		remaining := params.Limit
		changed := true
		for remaining > 0 && changed {
			changed = false
			for _, sp := range spans {
				if remaining > 0 && sp.next > sp.first {
					sp.next--
					remaining--
					changed = true
				}
			}
		}
	}

	assign := make(map[int32]kgo.Offset)
	active := make(map[int32]bool)
	for _, sp := range spans {
		if sp.next < sp.end {
			assign[sp.partition] = kgo.NewOffset().At(sp.next)
			active[sp.partition] = true
		}
	}

	records := make([]ConsumedRecord, 0)

	if len(active) > 0 {
		consumer, releaseConsumer, err := acquireConsumer(assign)
		if err != nil {
			return nil, err
		}
		defer releaseConsumer()

		waitDur := 3 * time.Second
		if params.Receive {
			waitDur = 1200 * time.Millisecond
		}
		deadline := time.Now().Add(waitDur)
		stoppedEarly := false

		for len(active) > 0 && !stoppedEarly {
			rem := time.Until(deadline)
			if rem <= 0 {
				break
			}
			if rem > 250*time.Millisecond {
				rem = 250 * time.Millisecond
			}
			pctx, pcancel := context.WithTimeout(ctx, rem)
			fetches := consumer.PollRecords(pctx, params.Limit-len(records))
			pcancel()

			if err := fetches.Err0(); err != nil && err != context.DeadlineExceeded && err != context.Canceled {
				return nil, err
			}

			var loopErr error
			fetches.EachPartition(func(fp kgo.FetchTopicPartition) {
				if stoppedEarly {
					return
				}
				sp, ok := spanByPart[fp.Partition]
				if !ok || !active[fp.Partition] {
					return
				}
				if fp.Err != nil {
					return
				}
				for _, rec := range fp.Records {
					if rec.Offset < sp.next || rec.Offset >= sp.end {
						continue
					}
					if len(rec.Key) > MaxBytes || len(rec.Value) > MaxBytes {
						if params.Receive && len(records) > 0 {
							stoppedEarly = true
							return
						}
						stoppedEarly = true
						loopErr = Fail("RECORD_TOO_LARGE")
						return
					}
					built := buildConsumedRecord(ctx, cfg.SchemaRegistry, rec, params.DecodeFormat, params.LocalSchema)
					if canAcceptRecord != nil && !canAcceptRecord(built) {
						stoppedEarly = true
						return
					}
					records = append(records, built)
					if params.Receive {
						sp.next = rec.Offset + 1
					}
					if len(records) == params.Limit {
						stoppedEarly = true
						return
					}
				}
				if !stoppedEarly {
					reachedEnd := false
					if len(fp.Records) == 0 && (fp.LastStableOffset >= sp.end || fp.HighWatermark >= sp.end) {
						reachedEnd = true
					} else if len(fp.Records) > 0 && fp.Records[len(fp.Records)-1].Offset+1 >= sp.end {
						reachedEnd = true
					}
					if reachedEnd {
						if params.Receive && sp.next < sp.end {
							sp.next = sp.end
						}
						delete(active, fp.Partition)
						consumer.PauseFetchPartitions(map[string][]int32{topic: {fp.Partition}})
					}
				}
			})
			if loopErr != nil {
				return nil, loopErr
			}
		}
		if !params.Receive && len(records) == 0 && len(active) > 0 {
			return nil, Fail("TIMEOUT")
		}
	}

	out := &ConsumerQueryResult{
		Records: records,
		spans:   spans,
	}
	if params.Receive {
		out.Cursors = make(map[int32]int64, len(spans))
		partsCSV := make([]string, 0, len(spans))
		for _, sp := range spans {
			out.Cursors[sp.partition] = sp.next
			partsCSV = append(partsCSV, strconv.Itoa(int(sp.partition))+":"+strconv.FormatInt(sp.next, 10))
		}
		out.CursorCSV = strings.Join(partsCSV, ",")
	}
	return out, nil
}

func buildConsumedRecord(
	ctx context.Context,
	srCfg SchemaRegistryConfig,
	rec *kgo.Record,
	decodeFormat string,
	localSchema *CompiledLocalSchema,
) ConsumedRecord {
	keyNull := rec.Key == nil
	valNull := rec.Value == nil
	keyData := rec.Key
	if keyData == nil {
		keyData = []byte{}
	}
	valData := rec.Value
	if valData == nil {
		valData = []byte{}
	}

	var keyStr, keyB64 *string
	if !keyNull {
		ks := string(keyData)
		if !utf8.Valid(keyData) {
			ks = strings.ToValidUTF8(ks, "\uFFFD")
		}
		kb := base64.StdEncoding.EncodeToString(keyData)
		keyStr = &ks
		keyB64 = &kb
	}

	var valStr, valB64 *string
	if !valNull {
		vs := string(valData)
		if !utf8.Valid(valData) {
			vs = strings.ToValidUTF8(vs, "\uFFFD")
		}
		vb := base64.StdEncoding.EncodeToString(valData)
		valStr = &vs
		valB64 = &vb
	}

	var decoded DecodedPayloadInfo
	if !valNull && len(valData) > 0 {
		decoded = TryDecodeWithOptions(ctx, srCfg, valData, decodeFormat, localSchema)
	}

	return ConsumedRecord{
		Partition:         rec.Partition,
		Offset:            rec.Offset,
		TimestampMs:       rec.Timestamp.UnixMilli(),
		Key:               keyStr,
		Value:             valStr,
		KeyBase64:         keyB64,
		ValueBase64:       valB64,
		KeyNull:           keyNull,
		ValueNull:         valNull,
		Compression:       decoded.Compression,
		DecompressedValue: decoded.DecompressedValue,
		HeadersSummary:    formatHeaders(rec.Headers),
		Headers:           BuildLosslessHeaders(rec.Headers),
		DecodedJSON:       decoded.DecodedJSON,
		SchemaID:          decoded.SchemaID,
		SchemaFormat:      decoded.SchemaFormat,
		rawKey:            keyData,
		rawVal:            valData,
	}
}

const (
	defaultSearchMaxScan    = 10_000
	hardSearchMaxScan       = 50_000
	defaultSearchMaxMatches = 200
	hardSearchMaxMatches    = 1_000
)

type SearchRecordsParams struct {
	Topic            string
	Partition        *int32
	StartTimestampMs *int64
	EndTimestampMs   *int64
	Query            string
	Regex            bool
	MaxScan          int
	MaxMatches       int
	DecodeFormat     string
	LocalSchema      *CompiledLocalSchema
}

type SearchRecordsResult struct {
	Matches      []ConsumedRecord `json:"matches"`
	Records      []ConsumedRecord `json:"records"`
	ScannedCount int              `json:"scannedCount"`
	DurationMs   int64            `json:"durationMs"`
	Truncated    bool             `json:"truncated"`
}

func recordMatchesQuery(rec *ConsumedRecord, lowerQuery string, re *regexp.Regexp) bool {
	if re == nil && lowerQuery == "" {
		return true
	}
	matchStr := func(s string) bool {
		if s == "" {
			return false
		}
		if re != nil {
			return re.MatchString(s)
		}
		return strings.Contains(strings.ToLower(s), lowerQuery)
	}

	if rec.Key != nil && matchStr(*rec.Key) {
		return true
	}
	if rec.Value != nil && matchStr(*rec.Value) {
		return true
	}
	if matchStr(rec.DecompressedValue) {
		return true
	}
	if matchStr(rec.DecodedJSON) {
		return true
	}
	for _, h := range rec.Headers {
		if matchStr(h.Key) || matchStr(h.ValueUTF8) {
			return true
		}
	}
	return false
}

// ExecuteSearchRecords streams up to MaxScan records across partitions via kgo, matching query
// (substring or regex) against key, raw/decompressed/decoded value, and lossless headers.
func ExecuteSearchRecords(
	ctx context.Context,
	cfg ConnConfig,
	params SearchRecordsParams,
	acquireAdmin func() (*kgo.Client, func(), error),
	acquireConsumer func(assign map[int32]kgo.Offset) (*kgo.Client, func(), error),
) (*SearchRecordsResult, error) {
	started := time.Now()
	topic, err := ValidateTopicName(params.Topic)
	if err != nil {
		return nil, err
	}

	maxScan := params.MaxScan
	if maxScan <= 0 {
		maxScan = defaultSearchMaxScan
	}
	if maxScan > hardSearchMaxScan {
		maxScan = hardSearchMaxScan
	}

	maxMatches := params.MaxMatches
	if maxMatches <= 0 {
		maxMatches = defaultSearchMaxMatches
	}
	if maxMatches > hardSearchMaxMatches {
		maxMatches = hardSearchMaxMatches
	}

	var re *regexp.Regexp
	lowerQuery := strings.ToLower(params.Query)
	if params.Regex && params.Query != "" {
		compiled, err := regexp.Compile(params.Query)
		if err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		re = compiled
	}
	if params.StartTimestampMs != nil && params.EndTimestampMs != nil && *params.EndTimestampMs < *params.StartTimestampMs {
		return nil, Fail("INVALID_REQUEST")
	}

	metaClient, releaseAdmin, err := acquireAdmin()
	if err != nil {
		return nil, err
	}
	defer releaseAdmin()
	adm := kadm.NewClient(metaClient)

	actx, acancel := context.WithTimeout(ctx, 8*time.Second)
	defer acancel()

	td, err := describeExistingTopic(actx, adm, topic)
	if err != nil {
		return nil, err
	}

	var partIDs []int32
	for _, p := range td.Partitions {
		if params.Partition == nil || *params.Partition < 0 || p.Partition == *params.Partition {
			partIDs = append(partIDs, p.Partition)
		}
	}
	if len(partIDs) == 0 {
		return nil, Fail("TOPIC_NOT_FOUND")
	}
	if err := CheckSize(len(partIDs), MaxPartitions); err != nil {
		return nil, err
	}
	sort.Slice(partIDs, func(i, j int) bool { return partIDs[i] < partIDs[j] })

	starts, err := adm.ListStartOffsets(actx, topic)
	if err != nil {
		return nil, err
	}
	if err := starts.Error(); err != nil {
		return nil, err
	}
	ends, err := adm.ListCommittedOffsets(actx, topic)
	if err != nil {
		return nil, err
	}
	if err := ends.Error(); err != nil {
		return nil, err
	}

	var timeOffsets kadm.ListedOffsets
	hasStartTime := params.StartTimestampMs != nil && *params.StartTimestampMs > 0
	if hasStartTime {
		timeOffsets, err = adm.ListOffsetsAfterMilli(actx, *params.StartTimestampMs, topic)
		if err != nil {
			return nil, err
		}
		if err := timeOffsets.Error(); err != nil {
			return nil, err
		}
	}

	spanByPart := make(map[int32]*partitionSpan, len(partIDs))
	assign := make(map[int32]kgo.Offset)
	active := make(map[int32]bool)

	for _, id := range partIDs {
		st, _ := starts.Lookup(topic, id)
		en, _ := ends.Lookup(topic, id)
		desired := st.Offset
		if hasStartTime {
			if to, ok := timeOffsets.Lookup(topic, id); ok && to.Offset >= 0 {
				desired = to.Offset
			} else {
				desired = en.Offset
			}
		}
		if desired < st.Offset {
			desired = st.Offset
		}
		sp := &partitionSpan{
			partition: id,
			first:     st.Offset,
			next:      desired,
			end:       en.Offset,
		}
		spanByPart[id] = sp
		if sp.next < sp.end {
			assign[id] = kgo.NewOffset().At(sp.next)
			active[id] = true
		}
	}

	matches := make([]ConsumedRecord, 0)
	scannedCount := 0
	truncated := false

	if len(active) > 0 {
		consumer, releaseConsumer, err := acquireConsumer(assign)
		if err != nil {
			return nil, err
		}
		defer releaseConsumer()

		// Stream polls up to 45s (or caller context deadline)
		deadline := time.Now().Add(45 * time.Second)
		if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
			deadline = dl
		}
		idleStreak := 0
		stoppedByCap := false

		for len(active) > 0 && !stoppedByCap {
			rem := time.Until(deadline)
			if rem <= 0 {
				truncated = true
				break
			}
			pollWait := rem
			if pollWait > 400*time.Millisecond {
				pollWait = 400 * time.Millisecond
			}
			batchSize := maxScan - scannedCount
			if batchSize > 2000 {
				batchSize = 2000
			}
			pctx, pcancel := context.WithTimeout(ctx, pollWait)
			fetches := consumer.PollRecords(pctx, batchSize)
			pcancel()

			if err := fetches.Err0(); err != nil && err != context.DeadlineExceeded && err != context.Canceled {
				return nil, err
			}

			gotAny := false
			fetches.EachPartition(func(fp kgo.FetchTopicPartition) {
				if stoppedByCap {
					return
				}
				sp, ok := spanByPart[fp.Partition]
				if !ok || !active[fp.Partition] || fp.Err != nil {
					return
				}
				for _, rec := range fp.Records {
					if rec.Offset < sp.next || rec.Offset >= sp.end {
						continue
					}
					gotAny = true
					sp.next = rec.Offset + 1

					tsMs := rec.Timestamp.UnixMilli()
					if params.StartTimestampMs != nil && *params.StartTimestampMs > 0 && tsMs < *params.StartTimestampMs {
						continue
					}
					if params.EndTimestampMs != nil && *params.EndTimestampMs > 0 && tsMs > *params.EndTimestampMs {
						// Skip out-of-window record; continue until sp.end or scan cap
						scannedCount++
						if scannedCount >= maxScan {
							stoppedByCap = true
							return
						}
						continue
					}

					scannedCount++
					if len(rec.Key) <= MaxBytes && len(rec.Value) <= MaxBytes {
						built := buildConsumedRecord(ctx, cfg.SchemaRegistry, rec, params.DecodeFormat, params.LocalSchema)
						if recordMatchesQuery(&built, lowerQuery, re) {
							matches = append(matches, built)
							if len(matches) >= maxMatches {
								stoppedByCap = true
								return
							}
						}
					}
					if scannedCount >= maxScan {
						stoppedByCap = true
						return
					}
				}

				if !stoppedByCap {
					reachedEnd := sp.next >= sp.end
					if !reachedEnd && len(fp.Records) == 0 && (fp.LastStableOffset >= sp.end || fp.HighWatermark >= sp.end) {
						reachedEnd = true
					}
					if reachedEnd {
						delete(active, fp.Partition)
						consumer.PauseFetchPartitions(map[string][]int32{topic: {fp.Partition}})
					}
				}
			})

			if stoppedByCap {
				// Determine whether unread records still remained on any active partition
				for pid := range active {
					if sp := spanByPart[pid]; sp != nil && sp.next < sp.end {
						truncated = true
						break
					}
				}
				break
			}
			if !gotAny {
				idleStreak++
				if idleStreak >= 10 {
					truncated = len(active) > 0
					break
				}
			} else {
				idleStreak = 0
			}
		}
	}

	return &SearchRecordsResult{
		Matches:      matches,
		Records:      matches,
		ScannedCount: scannedCount,
		DurationMs:   time.Since(started).Milliseconds(),
		Truncated:    truncated,
	}, nil
}

func formatHeaders(headers []kgo.RecordHeader) string {
	if len(headers) == 0 {
		return ""
	}
	var b strings.Builder
	for _, h := range headers {
		if b.Len() >= MaxHeaders-4 {
			break
		}
		if b.Len() > 0 {
			b.WriteString(", ")
		}
		runes := []rune(h.Key)
		limit := len(runes)
		if limit > 128 {
			limit = 128
		}
		for i := 0; i < limit; i++ {
			ch := runes[i]
			if unicode.IsControl(ch) || ch == ',' || ch == '=' {
				b.WriteByte('?')
			} else {
				b.WriteRune(ch)
			}
		}
		if len(runes) > 128 {
			b.WriteRune('…')
		}
		b.WriteByte('=')
		if h.Value == nil {
			b.WriteString("null")
		} else {
			sample := h.Value
			if len(sample) > 48 {
				sample = sample[:48]
			}
			b.WriteString("b64:")
			b.WriteString(base64.StdEncoding.EncodeToString(sample))
			if len(h.Value) > 48 {
				b.WriteRune('…')
			}
		}
	}
	out := b.String()
	if len(out) > MaxHeaders {
		r := []rune(out)
		for len(string(r)) > MaxHeaders-3 && len(r) > 0 {
			r = r[:len(r)-1]
		}
		return string(r) + "…"
	}
	return out
}

func parseCursors(csv string, selected *int32) (map[int32]int64, error) {
	if csv == "" {
		return nil, nil
	}
	entries := strings.Split(csv, ",")
	if err := CheckSize(len(entries), MaxPartitions); err != nil {
		return nil, err
	}
	cursors := make(map[int32]int64, len(entries))
	prev := int32(-1)
	for _, entry := range entries {
		colon := strings.IndexByte(entry, ':')
		if colon < 1 || colon > 10 || len(entry)-colon > 20 {
			return nil, Fail("INVALID_REQUEST")
		}
		id64, err := ParseNumber(entry[:colon], 0, int64(1<<31-1))
		if err != nil {
			return nil, err
		}
		offset, err := ParseNumber(entry[colon+1:], 0, int64(1<<63-1))
		if err != nil {
			return nil, err
		}
		id := int32(id64)
		if id <= prev || (selected != nil && id != *selected) {
			return nil, Fail("INVALID_REQUEST")
		}
		cursors[id] = offset
		prev = id
	}
	return cursors, nil
}
