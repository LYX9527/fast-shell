package kafkaplugin

import (
	"context"
	"encoding/base64"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
)

type partitionSpan struct {
	partition int32
	first     int64
	next      int64
	end       int64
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
	if receive {
		cRaw, err := req.Arg(5, MaxPartitions*31)
		if err != nil {
			return err
		}
		cursors, err = parseCursors(cRaw, selected)
		if err != nil {
			return err
		}
	}

	// Step 1: Discover partitions and start / read_committed LSO end / timestamp offsets via kadm
	metaOpts, err := BuildClientOptions(req, kgo.RequestRetries(2))
	if err != nil {
		return err
	}
	metaClient, err := kgo.NewClient(metaOpts.Opts...)
	if err != nil {
		return err
	}
	defer metaClient.Close()
	adm := kadm.NewClient(metaClient)

	actx, acancel := context.WithTimeout(ctx, 6*time.Second)
	defer acancel()

	td, err := describeExistingTopic(actx, adm, topic)
	if err != nil {
		return err
	}

	var partIDs []int32
	partSet := make(map[int32]bool)
	for _, p := range td.Partitions {
		if selected == nil || p.Partition == *selected {
			partIDs = append(partIDs, p.Partition)
			partSet[p.Partition] = true
		}
	}
	if len(partIDs) == 0 {
		return Fail("TOPIC_NOT_FOUND")
	}
	if err := CheckSize(len(partIDs), MaxPartitions); err != nil {
		return err
	}
	for cp := range cursors {
		if !partSet[cp] {
			return Fail("OFFSET_OUT_OF_RANGE")
		}
	}
	sort.Slice(partIDs, func(i, j int) bool { return partIDs[i] < partIDs[j] })

	starts, err := adm.ListStartOffsets(actx, topic)
	if err != nil {
		return err
	}
	if err := starts.Error(); err != nil {
		return err
	}
	// ListCommittedOffsets queries ReadCommitted Last Stable Offset (LSO), matching isolation.level=read_committed!
	ends, err := adm.ListCommittedOffsets(actx, topic)
	if err != nil {
		return err
	}
	if err := ends.Error(); err != nil {
		return err
	}

	var timeOffsets kadm.ListedOffsets
	if mode == "time" {
		needTime := false
		for _, id := range partIDs {
			if _, has := cursors[id]; !has {
				needTime = true
				break
			}
		}
		if needTime {
			timeOffsets, err = adm.ListOffsetsAfterMilli(actx, point, topic)
			if err != nil {
				return err
			}
			if err := timeOffsets.Error(); err != nil {
				return err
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
		if cur, has := cursors[id]; has {
			if cur < sp.first || cur > sp.end {
				return Fail("OFFSET_OUT_OF_RANGE")
			}
			sp.next = cur
		} else {
			var desired int64
			switch mode {
			case "latest":
				desired = sp.end
			case "offset":
				desired = point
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
			if receive {
				if sp.first > sp.end || (mode == "offset" && desired > sp.end) {
					return Fail("OFFSET_OUT_OF_RANGE")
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

	if !receive && mode == "latest" {
		remaining := limit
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

	if len(active) > 0 {
		fetchOpts, err := BuildClientOptions(req,
			kgo.ConsumePartitions(map[string]map[int32]kgo.Offset{topic: assign}),
			kgo.FetchIsolationLevel(kgo.ReadCommitted()),
			kgo.FetchMaxBytes(4*MiB),
			kgo.FetchMaxPartitionBytes(2*MiB),
		)
		if err != nil {
			return err
		}
		consumer, err := kgo.NewClient(fetchOpts.Opts...)
		if err != nil {
			return err
		}
		defer consumer.Close()

		var cursorReserve int64
		if receive {
			cursorReserve = int64(len(spans)) * EncodedRowSize("cursor", []byte("2147483647"), []byte("9223372036854775807"))
		}

		waitDur := 3 * time.Second
		if receive {
			waitDur = 1200 * time.Millisecond
		}
		deadline := time.Now().Add(waitDur)
		emitted := 0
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
			fetches := consumer.PollRecords(pctx, limit-emitted)
			pcancel()

			if err := fetches.Err0(); err != nil && err != context.DeadlineExceeded && err != context.Canceled {
				return err
			}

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
						if receive && emitted > 0 {
							stoppedEarly = true
							return
						}
						stoppedEarly = true
						err = Fail("RECORD_TOO_LARGE")
						return
					}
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
					if !reply.TryRow(cursorReserve, "record",
						[]byte(strconv.Itoa(int(rec.Partition))),
						[]byte(strconv.FormatInt(rec.Offset, 10)),
						[]byte(strconv.FormatInt(rec.Timestamp.UnixMilli(), 10)),
						keyData,
						valData,
						[]byte(strconv.FormatBool(keyNull)),
						[]byte(strconv.FormatBool(valNull)),
						[]byte(formatHeaders(rec.Headers)),
					) {
						stoppedEarly = true
						return
					}
					if receive {
						sp.next = rec.Offset + 1
					}
					emitted++
					if emitted == limit {
						stoppedEarly = true
						return
					}
				}
				// Advance through compacted gaps or aborted transactional markers up to min(sp.end, HighWatermark / LogStartOffset).
				// When all non-aborted records up to sp.end in this partition fetch were consumed (len(fp.Records) == 0 or last offset < sp.end),
				// check if broker already reached >= sp.end.
				if !stoppedEarly {
					// In ReadCommitted mode, if fp returned up to LSO (or 0 visible records because remaining offsets < sp.end are aborted + marker),
					// fp.LastStableOffset >= sp.end and we processed the entire partition batch without hitting max bytes.
					reachedEnd := false
					if len(fp.Records) == 0 && (fp.LastStableOffset >= sp.end || fp.HighWatermark >= sp.end) {
						reachedEnd = true
					} else if len(fp.Records) > 0 && fp.Records[len(fp.Records)-1].Offset+1 >= sp.end {
						reachedEnd = true
					}
					if reachedEnd {
						if receive && sp.next < sp.end {
							sp.next = sp.end
						}
						delete(active, fp.Partition)
						consumer.PauseFetchPartitions(map[string][]int32{topic: {fp.Partition}})
					}
				}
			})
			if err != nil {
				return err
			}
		}
		if !receive && emitted == 0 && len(active) > 0 {
			return Fail("TIMEOUT")
		}
	}

	if receive {
		for _, sp := range spans {
			if err := reply.RowStrings("cursor", strconv.Itoa(int(sp.partition)), strconv.FormatInt(sp.next, 10)); err != nil {
				return err
			}
		}
	}
	return nil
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
