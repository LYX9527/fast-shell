package kafkaplugin

import (
	"context"
	"encoding/json"
	"github.com/twmb/franz-go/pkg/kadm"
	"github.com/twmb/franz-go/pkg/kgo"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

func (d *Daemon) dispatch(ctx context.Context, req DaemonRequest, writeStarted *atomic.Bool) (any, error) {
	op := strings.TrimSpace(req.Op)
	if op == "ping" {
		return map[string]any{"pong": true}, nil
	}

	if op == "decodeRecord" || op == "decodePayload" {
		cfg, err := req.Conn.ToConnConfig()
		if err != nil {
			return nil, err
		}
		var p struct {
			ValueBase64         string `json:"valueBase64"`
			Value               string `json:"value"`
			Encoding            string `json:"encoding"`
			DecodeFormat        string `json:"decodeFormat"`
			LocalSchemaKind     string `json:"localSchemaKind,omitempty"`
			SchemaKind          string `json:"schemaKind,omitempty"`
			LocalSchemaText     string `json:"localSchemaText,omitempty"`
			SchemaText          string `json:"schemaText,omitempty"`
			ProtobufMessageType string `json:"protobufMessageType,omitempty"`
			MessageType         string `json:"messageType,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		schemaKind := nonEmptyKafkaStr(p.LocalSchemaKind, p.SchemaKind)
		schemaText := nonEmptyKafkaStr(p.LocalSchemaText, p.SchemaText)
		msgType := nonEmptyKafkaStr(p.ProtobufMessageType, p.MessageType)
		localSchema, err := CompileLocalSchema(schemaKind, schemaText, msgType)
		if err != nil {
			return nil, err
		}
		var rawBytes []byte
		if p.ValueBase64 != "" {
			rawBytes, err = DecodePayloadString(p.ValueBase64, "base64")
		} else {
			rawBytes, err = DecodePayloadString(p.Value, p.Encoding)
		}
		if err != nil {
			return nil, err
		}
		info := TryDecodeWithOptions(ctx, cfg.SchemaRegistry, rawBytes, p.DecodeFormat, localSchema)
		return map[string]any{
			"decodedJson":       info.DecodedJSON,
			"schemaId":          info.SchemaID,
			"schemaFormat":      info.SchemaFormat,
			"compression":       info.Compression,
			"decompressedValue": info.DecompressedValue,
		}, nil
	}

	cfg, err := req.Conn.ToConnConfig()
	if err != nil {
		return nil, err
	}

	if op == "schema" {
		var p struct {
			ID int64 `json:"id"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		if p.ID < 0 || !cfg.SchemaRegistry.Configured() {
			return nil, Fail("REGISTRY_INVALID_URL")
		}
		cached, err := FetchCachedSchema(ctx, cfg.SchemaRegistry, p.ID)
		if err != nil {
			return nil, err
		}
		return json.RawMessage(cached.RawJSON), nil
	}

	if op == "fetch" || op == "receive" {
		var p struct {
			Topic               string           `json:"topic"`
			Partition           *int32           `json:"partition,omitempty"`
			Mode                string           `json:"mode"`
			Point               int64            `json:"point,omitempty"`
			Offset              *int64           `json:"offset,omitempty"`
			TimestampMs         *int64           `json:"timestampMs,omitempty"`
			Limit               int              `json:"limit"`
			Cursors             map[string]int64 `json:"cursors,omitempty"`
			CursorCSV           string           `json:"cursorCsv,omitempty"`
			DecodeFormat        string           `json:"decodeFormat,omitempty"`
			LocalSchemaKind     string           `json:"localSchemaKind,omitempty"`
			SchemaKind          string           `json:"schemaKind,omitempty"`
			LocalSchemaText     string           `json:"localSchemaText,omitempty"`
			SchemaText          string           `json:"schemaText,omitempty"`
			ProtobufMessageType string           `json:"protobufMessageType,omitempty"`
			MessageType         string           `json:"messageType,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		localSchema, err := CompileLocalSchema(
			nonEmptyKafkaStr(p.LocalSchemaKind, p.SchemaKind),
			nonEmptyKafkaStr(p.LocalSchemaText, p.SchemaText),
			nonEmptyKafkaStr(p.ProtobufMessageType, p.MessageType),
		)
		if err != nil {
			return nil, err
		}
		if p.Partition != nil && *p.Partition < 0 {
			p.Partition = nil
		}
		mode := strings.ToLower(strings.TrimSpace(p.Mode))
		if mode == "" {
			mode = "earliest"
		}
		point := p.Point
		if mode == "offset" && p.Offset != nil {
			point = *p.Offset
		} else if mode == "time" && p.TimestampMs != nil {
			point = *p.TimestampMs
		}
		limit := p.Limit
		if limit <= 0 {
			limit = 100
		}
		if limit > MaxFetch {
			limit = MaxFetch
		}

		var cursors map[int32]int64
		if op == "receive" {
			if len(p.Cursors) > 0 {
				cursors = make(map[int32]int64, len(p.Cursors))
				for kStr, off := range p.Cursors {
					pid, err := strconv.ParseInt(kStr, 10, 32)
					if err != nil || pid < 0 || off < 0 {
						return nil, Fail("INVALID_REQUEST")
					}
					part := int32(pid)
					if p.Partition != nil && part != *p.Partition {
						return nil, Fail("INVALID_REQUEST")
					}
					cursors[part] = off
				}
			} else if strings.TrimSpace(p.CursorCSV) != "" {
				var errCur error
				cursors, errCur = parseCursors(strings.TrimSpace(p.CursorCSV), p.Partition)
				if errCur != nil {
					return nil, errCur
				}
			}
		}

		qParams := ConsumerQueryParams{
			Receive:      op == "receive",
			Topic:        p.Topic,
			Partition:    p.Partition,
			Mode:         mode,
			Point:        point,
			Limit:        limit,
			Cursors:      cursors,
			DecodeFormat: p.DecodeFormat,
			LocalSchema:  localSchema,
		}
		return ExecuteConsumerQuery(
			ctx,
			cfg,
			qParams,
			func() (*kgo.Client, func(), error) {
				return d.pool.AcquireShared(cfg, false)
			},
			func(assign map[int32]kgo.Offset) (*kgo.Client, func(), error) {
				return d.pool.AcquireConsumer(cfg, qParams.Topic, assign)
			},
			nil,
			nil,
		)
	}

	if op == "searchRecords" {
		var p struct {
			Topic               string `json:"topic"`
			Partition           *int32 `json:"partition,omitempty"`
			StartTimestampMs    *int64 `json:"startTimestampMs,omitempty"`
			EndTimestampMs      *int64 `json:"endTimestampMs,omitempty"`
			Query               string `json:"query"`
			Keyword             string `json:"keyword,omitempty"`
			Regex               bool   `json:"regex"`
			MaxScan             int    `json:"maxScan,omitempty"`
			MaxMatches          int    `json:"maxMatches,omitempty"`
			Limit               int    `json:"limit,omitempty"`
			DecodeFormat        string `json:"decodeFormat,omitempty"`
			LocalSchemaKind     string `json:"localSchemaKind,omitempty"`
			SchemaKind          string `json:"schemaKind,omitempty"`
			LocalSchemaText     string `json:"localSchemaText,omitempty"`
			SchemaText          string `json:"schemaText,omitempty"`
			ProtobufMessageType string `json:"protobufMessageType,omitempty"`
			MessageType         string `json:"messageType,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		localSchema, err := CompileLocalSchema(
			nonEmptyKafkaStr(p.LocalSchemaKind, p.SchemaKind),
			nonEmptyKafkaStr(p.LocalSchemaText, p.SchemaText),
			nonEmptyKafkaStr(p.ProtobufMessageType, p.MessageType),
		)
		if err != nil {
			return nil, err
		}
		queryStr := p.Query
		if queryStr == "" {
			queryStr = p.Keyword
		}
		maxMatches := p.MaxMatches
		if maxMatches <= 0 {
			maxMatches = p.Limit
		}
		sParams := SearchRecordsParams{
			Topic:            p.Topic,
			Partition:        p.Partition,
			StartTimestampMs: p.StartTimestampMs,
			EndTimestampMs:   p.EndTimestampMs,
			Query:            queryStr,
			Regex:            p.Regex,
			MaxScan:          p.MaxScan,
			MaxMatches:       maxMatches,
			DecodeFormat:     p.DecodeFormat,
			LocalSchema:      localSchema,
		}
		return ExecuteSearchRecords(
			ctx,
			cfg,
			sParams,
			func() (*kgo.Client, func(), error) {
				return d.pool.AcquireShared(cfg, false)
			},
			func(assign map[int32]kgo.Offset) (*kgo.Client, func(), error) {
				return d.pool.AcquireConsumer(cfg, sParams.Topic, assign)
			},
		)
	}

	if op == "replayRecord" {
		var p replayRecordParams
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		topic, manualPart, keyBytes, keyIsNull, valBytes, valIsNull, headers, err := prepareReplayRecordPayload(p)
		if err != nil {
			return nil, err
		}

		sharedClient, releaseShared, err := d.pool.AcquireShared(cfg, false)
		if err != nil {
			return nil, err
		}
		pctx, pcancel := context.WithTimeout(ctx, 8*time.Second)
		defer pcancel()

		td, err := describeExistingTopic(pctx, kadm.NewClient(sharedClient), topic)
		if err != nil {
			releaseShared()
			return nil, err
		}
		if manualPart != nil && int(*manualPart) >= len(td.Partitions) {
			releaseShared()
			return nil, Fail("INVALID_REQUEST")
		}

		prodClient := sharedClient
		releaseProd := releaseShared
		if manualPart != nil {
			releaseShared()
			prodClient, releaseProd, err = d.pool.AcquireShared(cfg, true)
			if err != nil {
				return nil, err
			}
		}
		defer releaseProd()

		rec := &kgo.Record{
			Topic:   topic,
			Headers: headers,
		}
		if manualPart != nil {
			rec.Partition = *manualPart
		}
		if !keyIsNull {
			rec.Key = keyBytes
		}
		if !valIsNull {
			rec.Value = valBytes
		}

		writeStarted.Store(true)
		res := prodClient.ProduceSync(pctx, rec)
		if err := res.FirstErr(); err != nil {
			return nil, err
		}
		produced := res[0].Record
		return ProducedRecordResult{
			Topic:       topic,
			Partition:   produced.Partition,
			Offset:      produced.Offset,
			TimestampMs: produced.Timestamp.UnixMilli(),
		}, nil
	}

	if op == "produce" {
		var p struct {
			Topic       string        `json:"topic"`
			Partition   *int32        `json:"partition,omitempty"`
			Key         *string       `json:"key"`
			KeyEncoding string        `json:"keyEncoding,omitempty"`
			KeyBase64   *string       `json:"keyBase64,omitempty"`
			Value       *string       `json:"value"`
			ValEncoding string        `json:"valueEncoding,omitempty"`
			ValueBase64 *string       `json:"valueBase64,omitempty"`
			Headers     []HeaderInput `json:"headers,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		topic, err := ValidateTopicName(p.Topic)
		if err != nil {
			return nil, err
		}
		headers, err := ParseHeaderInputs(p.Headers)
		if err != nil {
			return nil, err
		}

		var keyBytes []byte
		keyNull := true
		if p.KeyBase64 != nil {
			keyBytes, err = DecodePayloadString(*p.KeyBase64, "base64")
			if err != nil {
				return nil, err
			}
			keyNull = false
		} else if p.Key != nil {
			keyBytes, err = DecodePayloadString(*p.Key, p.KeyEncoding)
			if err != nil {
				return nil, err
			}
			keyNull = false
		}

		var valBytes []byte
		valNull := true
		if p.ValueBase64 != nil {
			valBytes, err = DecodePayloadString(*p.ValueBase64, "base64")
			if err != nil {
				return nil, err
			}
			valNull = false
		} else if p.Value != nil {
			valBytes, err = DecodePayloadString(*p.Value, p.ValEncoding)
			if err != nil {
				return nil, err
			}
			valNull = false
		}

		// Verify topic & partition count on shared client
		sharedClient, releaseShared, err := d.pool.AcquireShared(cfg, false)
		if err != nil {
			return nil, err
		}
		pctx, pcancel := context.WithTimeout(ctx, 8*time.Second)
		defer pcancel()

		td, err := describeExistingTopic(pctx, kadm.NewClient(sharedClient), topic)
		if err != nil {
			releaseShared()
			return nil, err
		}
		if p.Partition != nil && (*p.Partition < 0 || int(*p.Partition) >= len(td.Partitions)) {
			releaseShared()
			return nil, Fail("INVALID_REQUEST")
		}

		prodClient := sharedClient
		releaseProd := releaseShared
		if p.Partition != nil {
			releaseShared()
			prodClient, releaseProd, err = d.pool.AcquireShared(cfg, true)
			if err != nil {
				return nil, err
			}
		}
		defer releaseProd()

		rec := &kgo.Record{
			Topic:   topic,
			Headers: headers,
		}
		if p.Partition != nil {
			rec.Partition = *p.Partition
		}
		if !keyNull {
			rec.Key = keyBytes
		}
		if !valNull {
			rec.Value = valBytes
		}

		writeStarted.Store(true)
		res := prodClient.ProduceSync(pctx, rec)
		if err := res.FirstErr(); err != nil {
			return nil, err
		}
		produced := res[0].Record
		return ProducedRecordResult{
			Topic:       topic,
			Partition:   produced.Partition,
			Offset:      produced.Offset,
			TimestampMs: produced.Timestamp.UnixMilli(),
		}, nil
	}

	// All Admin operations reuse the pooled shared client
	cl, release, err := d.pool.AcquireShared(cfg, false)
	if err != nil {
		return nil, err
	}
	defer release()
	adm := kadm.NewClient(cl)

	actx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()

	switch op {
	case "health":
		return execHealth(actx, adm)

	case "topics":
		return execTopics(actx, adm)

	case "topic":
		var p struct {
			Topic string `json:"topic"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		parts, err := execTopicPartitions(actx, adm, p.Topic)
		if err != nil {
			return nil, err
		}
		return map[string]any{"topic": p.Topic, "partitions": parts}, nil

	case "configs":
		var p struct {
			Topic string `json:"topic"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		cfgs, err := execTopicConfigs(actx, adm, p.Topic)
		if err != nil {
			return nil, err
		}
		return map[string]any{"topic": p.Topic, "configs": cfgs}, nil

	case "groups":
		return execGroups(actx, adm)

	case "group":
		var p struct {
			Group string `json:"group"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		return execGroupDetail(actx, adm, p.Group)

	case "createTopic":
		var p struct {
			Topic             string             `json:"topic"`
			Partitions        int32              `json:"partitions"`
			ReplicationFactor int16              `json:"replicationFactor"`
			Configs           map[string]*string `json:"configs,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		tName, err := ValidateTopicName(p.Topic)
		if err != nil {
			return nil, err
		}
		if p.Partitions < 1 || p.Partitions > MaxPartitions || p.ReplicationFactor < 1 {
			return nil, Fail("INVALID_REQUEST")
		}
		writeStarted.Store(true)
		resp, err := adm.CreateTopic(actx, p.Partitions, p.ReplicationFactor, p.Configs, tName)
		if err != nil {
			return nil, err
		}
		if resp.Err != nil {
			return nil, resp.Err
		}
		return map[string]any{"topic": tName, "created": true}, nil

	case "deleteTopic":
		var p struct {
			Topic string `json:"topic"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		tName, err := ValidateTopicName(p.Topic)
		if err != nil {
			return nil, err
		}
		writeStarted.Store(true)
		resp, err := adm.DeleteTopic(actx, tName)
		if err != nil {
			return nil, err
		}
		if resp.Err != nil {
			return nil, resp.Err
		}
		cl.PurgeTopicsFromClient(tName)
		return map[string]any{"topic": tName, "deleted": true}, nil

	case "deleteGroup":
		var p struct {
			Group string `json:"group"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		gID, err := ValidateGroupName(p.Group)
		if err != nil {
			return nil, err
		}
		writeStarted.Store(true)
		resp, err := adm.DeleteGroup(actx, gID)
		if err != nil {
			return nil, err
		}
		if resp.Err != nil {
			return nil, resp.Err
		}
		return map[string]any{"group": gID, "deleted": true}, nil

	case "resetGroupOffsets":
		var p struct {
			Group       string  `json:"group"`
			Topic       string  `json:"topic"`
			Partitions  []int32 `json:"partitions,omitempty"`
			Mode        string  `json:"mode"`
			Value       int64   `json:"value,omitempty"`
			Offset      *int64  `json:"offset,omitempty"`
			TimestampMs *int64  `json:"timestampMs,omitempty"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		point := p.Value
		if strings.EqualFold(p.Mode, "offset") && p.Offset != nil {
			point = *p.Offset
		} else if strings.EqualFold(p.Mode, "time") && p.TimestampMs != nil {
			point = *p.TimestampMs
		}
		return execResetGroupOffsets(actx, adm, p.Group, p.Topic, p.Partitions, p.Mode, point, writeStarted)

	case "alterTopicConfigs":
		var p struct {
			Topic   string          `json:"topic"`
			Configs json.RawMessage `json:"configs"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		cfgs, err := ParseAlterTopicConfigsJSON(string(p.Configs))
		if err != nil {
			return nil, err
		}
		return execAlterTopicConfigs(actx, adm, p.Topic, cfgs, writeStarted)

	case "createPartitions":
		var p struct {
			Topic           string `json:"topic"`
			TotalPartitions int    `json:"totalPartitions"`
		}
		if err := decodeDaemonParams(req.Params, &p); err != nil {
			return nil, err
		}
		res, err := execCreatePartitions(actx, adm, p.Topic, p.TotalPartitions, writeStarted)
		if err != nil {
			return nil, err
		}
		cl.PurgeTopicsFromClient(res.Topic)
		return res, nil

	default:
		return nil, Fail("INVALID_REQUEST")
	}
}

func nonEmptyKafkaStr(primary, fallback string) string {
	if strings.TrimSpace(primary) != "" {
		return primary
	}
	return fallback
}

type replayHeaderParam struct {
	Key         string  `json:"key"`
	ValueBase64 *string `json:"valueBase64,omitempty"`
	Value       *string `json:"value,omitempty"`
	ValueUTF8   *string `json:"valueUtf8,omitempty"`
	Encoding    string  `json:"encoding,omitempty"`
	IsNull      bool    `json:"isNull,omitempty"`
}

type replayRecordParams struct {
	TargetTopic     string              `json:"targetTopic"`
	Topic           string              `json:"topic,omitempty"`
	TargetPartition *int32              `json:"targetPartition,omitempty"`
	Partition       *int32              `json:"partition,omitempty"`
	KeyBase64       *string             `json:"keyBase64,omitempty"`
	Key             *string             `json:"key,omitempty"`
	KeyEncoding     string              `json:"keyEncoding,omitempty"`
	KeyNull         *bool               `json:"keyNull,omitempty"`
	ValueBase64     *string             `json:"valueBase64,omitempty"`
	Value           *string             `json:"value,omitempty"`
	ValEncoding     string              `json:"valueEncoding,omitempty"`
	ValueNull       *bool               `json:"valueNull,omitempty"`
	Headers         []replayHeaderParam `json:"headers,omitempty"`
}

func prepareReplayRecordPayload(p replayRecordParams) (
	topic string,
	manualPart *int32,
	keyBytes []byte,
	keyIsNull bool,
	valBytes []byte,
	valIsNull bool,
	headers []kgo.RecordHeader,
	err error,
) {
	rawTopic := nonEmptyKafkaStr(p.TargetTopic, p.Topic)
	topic, err = ValidateTopicName(rawTopic)
	if err != nil {
		return
	}
	if len(p.Headers) > MaxHeaderCnt {
		err = Fail("LIMIT_EXCEEDED")
		return
	}
	headers = make([]kgo.RecordHeader, 0, len(p.Headers))
	var totalHdrBytes int
	for _, h := range p.Headers {
		if len(h.Key) > 4096 {
			err = Fail("INVALID_REQUEST")
			return
		}
		var hb []byte
		if !h.IsNull {
			switch {
			case h.ValueBase64 != nil:
				hb, err = DecodePayloadString(*h.ValueBase64, "base64")
			case h.Value != nil:
				hb, err = DecodePayloadString(*h.Value, h.Encoding)
			case h.ValueUTF8 != nil:
				hb, err = DecodePayloadString(*h.ValueUTF8, "utf-8")
			}
			if err != nil {
				return
			}
		}
		totalHdrBytes += len(h.Key) + len(hb)
		if totalHdrBytes > MaxBytes {
			err = Fail("RECORD_TOO_LARGE")
			return
		}
		headers = append(headers, kgo.RecordHeader{
			Key:   h.Key,
			Value: hb,
		})
	}

	if p.KeyNull != nil && *p.KeyNull {
		keyIsNull = true
	} else if p.KeyBase64 != nil {
		keyBytes, err = DecodePayloadString(*p.KeyBase64, "base64")
		if err != nil {
			return
		}
		keyIsNull = false
	} else if p.Key != nil {
		keyBytes, err = DecodePayloadString(*p.Key, p.KeyEncoding)
		if err != nil {
			return
		}
		keyIsNull = false
	} else {
		keyIsNull = true
	}

	if p.ValueNull != nil && *p.ValueNull {
		valIsNull = true
	} else if p.ValueBase64 != nil {
		valBytes, err = DecodePayloadString(*p.ValueBase64, "base64")
		if err != nil {
			return
		}
		valIsNull = false
	} else if p.Value != nil {
		valBytes, err = DecodePayloadString(*p.Value, p.ValEncoding)
		if err != nil {
			return
		}
		valIsNull = false
	} else {
		valIsNull = true
	}

	partPtr := p.TargetPartition
	if partPtr == nil {
		partPtr = p.Partition
	}
	if partPtr != nil && *partPtr >= 0 {
		manualPart = partPtr
	} else if partPtr != nil && *partPtr < -1 {
		err = Fail("INVALID_REQUEST")
		return
	}
	return
}
