package kafkaplugin

import (
	"context"
	"encoding/json"
	"sort"
	"strconv"
	"strings"
	"time"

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
