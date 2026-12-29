package mongoplugin

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

func isNullOrEmptyJSON(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null"))
}

// 5b. getMore & killCursors
func execGetMore(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB         string `json:"db"`
		Database   string `json:"database"`
		Collection string `json:"collection"`
		CursorID   int64  `json:"cursorId"`
		BatchSize  int    `json:"batchSize,omitempty"`
		Limit      int    `json:"limit,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	if p.CursorID == 0 {
		return map[string]any{
			"db":         db,
			"database":   db,
			"collection": coll,
			"documents":  []json.RawMessage{},
			"columns":    []string{},
			"cursorId":   int64(0),
			"hasMore":    false,
		}, nil
	}
	batchSize := p.BatchSize
	if batchSize <= 0 {
		batchSize = p.Limit
	}
	if batchSize <= 0 || batchSize > mongoMaxFindLimit {
		batchSize = mongoDefaultBatchSize
	}

	gmCmd := BSONDoc{
		{Key: "getMore", Value: p.CursorID},
		{Key: "collection", Value: coll},
		{Key: "batchSize", Value: int32(batchSize)},
	}
	gmReply, err := wc.RunCommand(ctx, db, gmCmd)
	if err != nil {
		return nil, err
	}
	docs, nextCursorID := extractSingleCursorBatch(gmReply, "nextBatch", batchSize)
	ejsonDocs := make([]json.RawMessage, len(docs))
	for i, d := range docs {
		rawDoc, mErr := MarshalRelaxedEJSONDoc(d)
		if mErr != nil {
			return nil, &MongoError{Code: "SERIALIZE_ERROR", Message: mErr.Error()}
		}
		ejsonDocs[i] = rawDoc
	}
	return map[string]any{
		"db":         db,
		"database":   db,
		"collection": coll,
		"documents":  ejsonDocs,
		"columns":    ExtractFlattenedColumns(docs),
		"cursorId":   nextCursorID,
		"hasMore":    nextCursorID != 0,
	}, nil
}

func execKillCursors(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB         string  `json:"db"`
		Database   string  `json:"database"`
		Collection string  `json:"collection"`
		CursorID   int64   `json:"cursorId,omitempty"`
		Cursors    []int64 `json:"cursors,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	var ids BSONArray
	for _, id := range p.Cursors {
		if id != 0 {
			ids = append(ids, id)
		}
	}
	if p.CursorID != 0 && len(ids) == 0 {
		ids = append(ids, p.CursorID)
	}
	if len(ids) == 0 {
		return map[string]any{"cursorsKilled": []int64{}}, nil
	}
	reply, err := wc.RunCommand(ctx, db, BSONDoc{
		{Key: "killCursors", Value: coll},
		{Key: "cursors", Value: ids},
	})
	if err != nil {
		return nil, err
	}
	var killed []int64
	if arr, ok := reply.LookupArray("cursorsKilled"); ok {
		for _, v := range arr {
			if n, ok := v.(int64); ok {
				killed = append(killed, n)
			}
		}
	}
	if killed == nil {
		killed = []int64{}
	}
	return map[string]any{"cursorsKilled": killed}, nil
}

// 6. insertOne
func execInsertOne(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB         string          `json:"db"`
		Database   string          `json:"database"`
		Collection string          `json:"collection"`
		Document   json.RawMessage `json:"document"`
		Doc        json.RawMessage `json:"doc,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	rawDoc := p.Document
	if isNullOrEmptyJSON(rawDoc) {
		rawDoc = p.Doc
	}
	if isNullOrEmptyJSON(rawDoc) {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "missing document"}
	}
	doc, err := ParseFlexibleEJSONDoc(rawDoc)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: err.Error()}
	}
	doc, insertedID := ensureDocID(doc)

	cmd := BSONDoc{
		{Key: "insert", Value: coll},
		{Key: "documents", Value: BSONArray{doc}},
		{Key: "ordered", Value: true},
	}
	reply, err := wc.RunCommand(ctx, db, cmd)
	if err != nil {
		return nil, err
	}
	if wErr := checkWriteErrors(reply); wErr != nil {
		return nil, wErr
	}

	idJSON, _ := MarshalRelaxedEJSON(insertedID)
	return map[string]any{
		"insertedCount": reply.LookupInt64("n"),
		"insertedId":    json.RawMessage(idJSON),
	}, nil
}

// 7. insertMany
func execInsertMany(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB         string          `json:"db"`
		Database   string          `json:"database"`
		Collection string          `json:"collection"`
		Documents  json.RawMessage `json:"documents"`
		Docs       json.RawMessage `json:"docs,omitempty"`
		Ordered    *bool           `json:"ordered,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	rawDocs := p.Documents
	if isNullOrEmptyJSON(rawDocs) {
		rawDocs = p.Docs
	}
	docs, err := ParseFlexibleEJSONArray(rawDocs)
	if err != nil || len(docs) == 0 {
		return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: "documents must be a non-empty JSON array of objects"}
	}
	ordered := true
	if p.Ordered != nil {
		ordered = *p.Ordered
	}

	insertedIDs := make([]json.RawMessage, len(docs))
	bsonArr := make(BSONArray, len(docs))
	for i := range docs {
		var idVal any
		docs[i], idVal = ensureDocID(docs[i])
		bsonArr[i] = docs[i]
		idBytes, _ := MarshalRelaxedEJSON(idVal)
		insertedIDs[i] = json.RawMessage(idBytes)
	}

	var totalInserted int64
	const batchCap = 1000
	for start := 0; start < len(bsonArr); start += batchCap {
		end := start + batchCap
		if end > len(bsonArr) {
			end = len(bsonArr)
		}
		cmd := BSONDoc{
			{Key: "insert", Value: coll},
			{Key: "documents", Value: bsonArr[start:end]},
			{Key: "ordered", Value: ordered},
		}
		reply, err := wc.RunCommand(ctx, db, cmd)
		if err != nil {
			return nil, err
		}
		totalInserted += reply.LookupInt64("n")
		if wErr := checkWriteErrors(reply); wErr != nil {
			return nil, wErr
		}
	}

	return map[string]any{
		"insertedCount": totalInserted,
		"insertedIds":   insertedIDs,
	}, nil
}

// 8. updateOne
func execUpdateOne(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB          string          `json:"db"`
		Database    string          `json:"database"`
		Collection  string          `json:"collection"`
		Filter      json.RawMessage `json:"filter,omitempty"`
		ID          json.RawMessage `json:"id,omitempty"`
		Replacement json.RawMessage `json:"replacement,omitempty"`
		Update      json.RawMessage `json:"update,omitempty"`
		Document    json.RawMessage `json:"document,omitempty"`
		Upsert      bool            `json:"upsert,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}

	var filterDoc BSONDoc
	if !isNullOrEmptyJSON(p.Filter) {
		filterDoc, err = ParseFlexibleEJSONDoc(p.Filter)
		if err != nil {
			return nil, &MongoError{Code: "INVALID_FILTER", Message: err.Error()}
		}
	} else if !isNullOrEmptyJSON(p.ID) {
		idVal, idErr := ParseEJSONValue(p.ID)
		if idErr != nil {
			return nil, &MongoError{Code: "INVALID_FILTER", Message: idErr.Error()}
		}
		// Convenient shorthand: if caller passed a bare 24-hex string id, try ObjectId if it looks like hex, or exact value
		if s, isStr := idVal.(string); isStr && len(s) == 24 {
			if oid, oErr := ParseObjectIDHex(s); oErr == nil {
				idVal = oid
			}
		}
		filterDoc = BSONDoc{{Key: "_id", Value: idVal}}
	} else {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "updateOne requires either filter or id"}
	}

	var uDoc BSONDoc
	if !isNullOrEmptyJSON(p.Replacement) {
		repDoc, err := ParseFlexibleEJSONDoc(p.Replacement)
		if err != nil {
			return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: err.Error()}
		}
		// Strip top-level _id from replacement if identical/present so MongoDB doesn't complain if omitted or ensure no $ operator keys
		for _, e := range repDoc {
			if strings.HasPrefix(e.Key, "$") {
				return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: "replacement document cannot contain $-prefixed update operators"}
			}
		}
		uDoc = repDoc.WithoutField("_id")
	} else if !isNullOrEmptyJSON(p.Update) {
		parsedUpd, err := ParseFlexibleEJSONDoc(p.Update)
		if err != nil || len(parsedUpd) == 0 {
			return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: "invalid update document"}
		}
		hasOperator := false
		for _, e := range parsedUpd {
			if strings.HasPrefix(e.Key, "$") {
				hasOperator = true
				break
			}
		}
		if hasOperator {
			uDoc = parsedUpd
		} else {
			uDoc = BSONDoc{{Key: "$set", Value: parsedUpd}}
		}
	} else if !isNullOrEmptyJSON(p.Document) {
		parsedDoc, err := ParseFlexibleEJSONDoc(p.Document)
		if err != nil {
			return nil, &MongoError{Code: "INVALID_DOCUMENT", Message: err.Error()}
		}
		hasOperator := false
		for _, e := range parsedDoc {
			if strings.HasPrefix(e.Key, "$") {
				hasOperator = true
				break
			}
		}
		if hasOperator {
			uDoc = parsedDoc
		} else {
			uDoc = parsedDoc.WithoutField("_id")
		}
	} else {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "updateOne requires either replacement, update, or document"}
	}

	updSpec := BSONDoc{
		{Key: "q", Value: filterDoc},
		{Key: "u", Value: uDoc},
		{Key: "multi", Value: false},
		{Key: "upsert", Value: p.Upsert},
	}
	cmd := BSONDoc{
		{Key: "update", Value: coll},
		{Key: "updates", Value: BSONArray{updSpec}},
		{Key: "ordered", Value: true},
	}
	reply, err := wc.RunCommand(ctx, db, cmd)
	if err != nil {
		return nil, err
	}
	if wErr := checkWriteErrors(reply); wErr != nil {
		return nil, wErr
	}

	out := map[string]any{
		"matchedCount":  reply.LookupInt64("n"),
		"modifiedCount": reply.LookupInt64("nModified"),
	}
	if upserted, ok := reply.LookupArray("upserted"); ok && len(upserted) > 0 {
		if u0, ok := upserted[0].(BSONDoc); ok {
			if idVal, hasID := u0.Lookup("_id"); hasID {
				if idJSON, mErr := MarshalRelaxedEJSON(idVal); mErr == nil {
					out["upsertedId"] = json.RawMessage(idJSON)
				}
			}
		}
	}
	return out, nil
}

// 9. deleteMany / deleteOne
func execDelete(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage, limit int32) (any, error) {
	var p struct {
		DB         string          `json:"db"`
		Database   string          `json:"database"`
		Collection string          `json:"collection"`
		Filter     json.RawMessage `json:"filter"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	filterDoc, err := ParseFlexibleEJSONDoc(p.Filter)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_FILTER", Message: err.Error()}
	}

	delSpec := BSONDoc{
		{Key: "q", Value: filterDoc},
		{Key: "limit", Value: limit}, // 0 = delete all matching documents, 1 = delete first match
	}
	cmd := BSONDoc{
		{Key: "delete", Value: coll},
		{Key: "deletes", Value: BSONArray{delSpec}},
		{Key: "ordered", Value: true},
	}
	reply, err := wc.RunCommand(ctx, db, cmd)
	if err != nil {
		return nil, err
	}
	if wErr := checkWriteErrors(reply); wErr != nil {
		return nil, wErr
	}
	return map[string]any{
		"deletedCount": reply.LookupInt64("n"),
	}, nil
}

// 10. aggregate (with per-stage intermediate counts & samples when explainStages: true)
type AggregateStageInfo struct {
	Index      int               `json:"index"`
	Stage      string            `json:"stage"`
	Count      int64             `json:"count"`
	DurationMs int64             `json:"durationMs"`
	Sample     []json.RawMessage `json:"sample,omitempty"`
}

func execAggregate(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB             string          `json:"db"`
		Database       string          `json:"database"`
		Collection     string          `json:"collection"`
		Pipeline       json.RawMessage `json:"pipeline"`
		ExplainStages  bool            `json:"explainStages,omitempty"`
		Limit          int             `json:"limit,omitempty"`
		BatchSize      int             `json:"batchSize,omitempty"`
		ReadPreference string          `json:"readPreference,omitempty"`
		KeepCursor     bool            `json:"keepCursor,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	stages, err := ParseFlexibleEJSONArray(p.Pipeline)
	if err != nil {
		return nil, &MongoError{Code: "INVALID_PIPELINE", Message: "pipeline must be an EJSON array of stage objects: " + err.Error()}
	}

	maxDocs := p.Limit
	if maxDocs <= 0 {
		maxDocs = mongoDefaultBatchSize
	}
	if maxDocs > mongoMaxFindLimit {
		maxDocs = mongoMaxFindLimit
	}
	batchSize := p.BatchSize
	if batchSize <= 0 || batchSize > maxDocs {
		batchSize = maxDocs
		if batchSize > mongoDefaultBatchSize {
			batchSize = mongoDefaultBatchSize
		}
	}

	pipeArr := make(BSONArray, len(stages))
	for i, s := range stages {
		pipeArr[i] = s
	}

	cmd := BSONDoc{
		{Key: "aggregate", Value: coll},
		{Key: "pipeline", Value: pipeArr},
		{Key: "cursor", Value: BSONDoc{{Key: "batchSize", Value: int32(batchSize)}}},
	}
	reply, err := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, cmd)
	if err != nil {
		return nil, err
	}
	var (
		docs     []BSONDoc
		cursorID int64
	)
	if p.KeepCursor {
		docs, cursorID = extractSingleCursorBatch(reply, "firstBatch", maxDocs)
	} else {
		docs, err = drainCursorDocsWithReadPref(ctx, wc, db, p.ReadPreference, reply, maxDocs, batchSize)
		if err != nil {
			return nil, err
		}
	}

	ejsonDocs := make([]json.RawMessage, len(docs))
	for i, d := range docs {
		rawDoc, mErr := MarshalRelaxedEJSONDoc(d)
		if mErr != nil {
			return nil, &MongoError{Code: "SERIALIZE_ERROR", Message: mErr.Error()}
		}
		ejsonDocs[i] = rawDoc
	}

	var stageMetrics []AggregateStageInfo
	if p.ExplainStages && len(stages) > 0 {
		stageMetrics = make([]AggregateStageInfo, 0, len(stages))
		hasWriteStage := false
		for i, st := range stages {
			stageName := ""
			if len(st) > 0 {
				stageName = st[0].Key
			}
			if stageName == "$out" || stageName == "$merge" {
				hasWriteStage = true
			}
			if hasWriteStage {
				stageMetrics = append(stageMetrics, AggregateStageInfo{
					Index: i,
					Stage: stageName,
					Count: int64(len(docs)),
				})
				continue
			}

			t0 := time.Now()
			// Compute intermediate count at prefix stages[:i+1]
			countPipe := make(BSONArray, i+2)
			copy(countPipe, pipeArr[:i+1])
			countPipe[i+1] = BSONDoc{{Key: "$count", Value: "n"}}

			var stageCount int64
			cCmd := BSONDoc{
				{Key: "aggregate", Value: coll},
				{Key: "pipeline", Value: countPipe},
				{Key: "cursor", Value: BSONDoc{{Key: "batchSize", Value: int32(1)}}},
			}
			if cRep, cErr := wc.RunCommand(ctx, db, cCmd); cErr == nil {
				if cDocs, dErr := drainCursorDocs(ctx, wc, db, cRep, 1); dErr == nil && len(cDocs) > 0 {
					stageCount = cDocs[0].LookupInt64("n")
				}
			}

			// Grab up to 3 preview sample docs at this stage
			var samples []json.RawMessage
			if stageCount > 0 {
				samplePipe := make(BSONArray, i+2)
				copy(samplePipe, pipeArr[:i+1])
				samplePipe[i+1] = BSONDoc{{Key: "$limit", Value: int32(3)}}
				sCmd := BSONDoc{
					{Key: "aggregate", Value: coll},
					{Key: "pipeline", Value: samplePipe},
					{Key: "cursor", Value: BSONDoc{{Key: "batchSize", Value: int32(3)}}},
				}
				if sRep, sErr := wc.RunCommand(ctx, db, sCmd); sErr == nil {
					if sDocs, dErr := drainCursorDocs(ctx, wc, db, sRep, 3); dErr == nil {
						for _, sd := range sDocs {
							if b, mErr := MarshalRelaxedEJSONDoc(sd); mErr == nil {
								samples = append(samples, b)
							}
						}
					}
				}
			}

			stageMetrics = append(stageMetrics, AggregateStageInfo{
				Index:      i,
				Stage:      stageName,
				Count:      stageCount,
				DurationMs: time.Since(t0).Milliseconds(),
				Sample:     samples,
			})
		}
	}

	res := map[string]any{
		"db":         db,
		"database":   db,
		"collection": coll,
		"documents":  ejsonDocs,
		"columns":    ExtractFlattenedColumns(docs),
	}
	if p.KeepCursor || cursorID != 0 {
		res["cursorId"] = cursorID
		res["hasMore"] = cursorID != 0
	}
	if p.ExplainStages {
		if stageMetrics == nil {
			stageMetrics = []AggregateStageInfo{}
		}
		res["stages"] = stageMetrics
	}
	return res, nil
}

// 11. listIndexes
type IndexItem struct {
	Name               string          `json:"name"`
	Key                json.RawMessage `json:"key"`
	Unique             bool            `json:"unique"`
	Sparse             bool            `json:"sparse"`
	ExpireAfterSeconds *int64          `json:"expireAfterSeconds,omitempty"`
	Version            int64           `json:"v"`
}

func execListIndexes(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB             string `json:"db"`
		Database       string `json:"database"`
		Collection     string `json:"collection"`
		ReadPreference string `json:"readPreference,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}

	reply, err := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, BSONDoc{{Key: "listIndexes", Value: coll}})
	if err != nil {
		// Non-existent collection returns NamespaceNotFound (code 26) -> empty index list
		var me *MongoError
		if errors.As(err, &me) && me.ServerCode == 26 {
			return map[string]any{"indexes": []IndexItem{}}, nil
		}
		return nil, err
	}
	docs, err := drainCursorDocs(ctx, wc, db, reply, 500)
	if err != nil {
		return nil, err
	}

	items := make([]IndexItem, 0, len(docs))
	for _, d := range docs {
		keyDoc, _ := d.LookupDoc("key")
		keyJSON, _ := MarshalRelaxedEJSONDoc(keyDoc)
		var ttlPtr *int64
		if _, hasTTL := d.Lookup("expireAfterSeconds"); hasTTL {
			v := d.LookupInt64("expireAfterSeconds")
			ttlPtr = &v
		}
		items = append(items, IndexItem{
			Name:               d.LookupString("name"),
			Key:                keyJSON,
			Unique:             d.LookupBool("unique"),
			Sparse:             d.LookupBool("sparse"),
			ExpireAfterSeconds: ttlPtr,
			Version:            d.LookupInt64("v"),
		})
	}
	return map[string]any{"indexes": items}, nil
}

// 12. createIndex
func execCreateIndex(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB                 string          `json:"db"`
		Database           string          `json:"database"`
		Collection         string          `json:"collection"`
		Keys               json.RawMessage `json:"keys"`
		Key                json.RawMessage `json:"key,omitempty"`
		Unique             bool            `json:"unique,omitempty"`
		Sparse             bool            `json:"sparse,omitempty"`
		Name               string          `json:"name,omitempty"`
		IndexName          string          `json:"indexName,omitempty"`
		ExpireAfterSeconds *int64          `json:"expireAfterSeconds,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	rawKeys := p.Keys
	if isNullOrEmptyJSON(rawKeys) {
		rawKeys = p.Key
	}
	keysDoc, err := ParseFlexibleEJSONDoc(rawKeys)
	if err != nil || len(keysDoc) == 0 {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "createIndex requires a non-empty keys object"}
	}

	idxName := strings.TrimSpace(nonEmptyStr(p.Name, p.IndexName))
	if idxName == "" {
		parts := make([]string, 0, len(keysDoc)*2)
		for _, e := range keysDoc {
			parts = append(parts, e.Key, fmt.Sprintf("%v", e.Value))
		}
		idxName = strings.Join(parts, "_")
	}

	idxSpec := BSONDoc{
		{Key: "key", Value: keysDoc},
		{Key: "name", Value: idxName},
	}
	if p.Unique {
		idxSpec = append(idxSpec, BSONElem{Key: "unique", Value: true})
	}
	if p.Sparse {
		idxSpec = append(idxSpec, BSONElem{Key: "sparse", Value: true})
	}
	if p.ExpireAfterSeconds != nil && *p.ExpireAfterSeconds >= 0 {
		idxSpec = append(idxSpec, BSONElem{Key: "expireAfterSeconds", Value: *p.ExpireAfterSeconds})
	}

	cmd := BSONDoc{
		{Key: "createIndexes", Value: coll},
		{Key: "indexes", Value: BSONArray{idxSpec}},
	}
	reply, err := wc.RunCommand(ctx, db, cmd)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"name":                           idxName,
		"createdCollectionAutomatically": reply.LookupBool("createdCollectionAutomatically"),
		"numIndexesBefore":               reply.LookupInt64("numIndexesBefore"),
		"numIndexesAfter":                reply.LookupInt64("numIndexesAfter"),
	}, nil
}

// 13. dropIndex
func execDropIndex(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB         string `json:"db"`
		Database   string `json:"database"`
		Collection string `json:"collection"`
		Name       string `json:"name"`
		IndexName  string `json:"indexName,omitempty"`
		Index      string `json:"index,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	coll, err := requireCollectionName(p.Collection)
	if err != nil {
		return nil, err
	}
	idxName := strings.TrimSpace(nonEmptyStr(nonEmptyStr(p.Name, p.IndexName), p.Index))
	if idxName == "" {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "dropIndex requires index name"}
	}

	cmd := BSONDoc{
		{Key: "dropIndexes", Value: coll},
		{Key: "index", Value: idxName},
	}
	reply, err := wc.RunCommand(ctx, db, cmd)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"dropped":     idxName,
		"nIndexesWas": reply.LookupInt64("nIndexesWas"),
	}, nil
}

// 14. runCommand
func execRunCommand(ctx context.Context, wc *WireConn, cfg ConnConfig, rawParams json.RawMessage) (any, error) {
	var p struct {
		DB             string          `json:"db"`
		Database       string          `json:"database"`
		Command        json.RawMessage `json:"command"`
		Cmd            json.RawMessage `json:"cmd,omitempty"`
		ReadPreference string          `json:"readPreference,omitempty"`
	}
	if err := decodeParams(rawParams, &p); err != nil {
		return nil, err
	}
	db := resolveDBName(nonEmptyStr(p.DB, p.Database), cfg)
	rawCmd := p.Command
	if isNullOrEmptyJSON(rawCmd) {
		rawCmd = p.Cmd
	}
	cmdDoc, err := ParseFlexibleEJSONDoc(rawCmd)
	if err != nil || len(cmdDoc) == 0 {
		return nil, &MongoError{Code: "INVALID_REQUEST", Message: "runCommand requires a non-empty command EJSON object"}
	}
	reply, err := wc.RunCommandWithReadPref(ctx, db, p.ReadPreference, cmdDoc)
	if err != nil {
		return nil, err
	}
	rawJSON, err := MarshalRelaxedEJSONDoc(reply)
	if err != nil {
		return nil, &MongoError{Code: "SERIALIZE_ERROR", Message: err.Error()}
	}
	return rawJSON, nil
}

// ============================================================================
// Cursor & Write Helpers
// ============================================================================

func extractSingleCursorBatch(reply BSONDoc, batchKey string, capDocs int) ([]BSONDoc, int64) {
	cursorDoc, ok := reply.LookupDoc("cursor")
	if !ok {
		return []BSONDoc{}, 0
	}
	var out []BSONDoc
	if batch, ok := cursorDoc.LookupArray(batchKey); ok {
		for _, item := range batch {
			if capDocs > 0 && len(out) >= capDocs {
				break
			}
			if d, ok := item.(BSONDoc); ok {
				out = append(out, d)
			}
		}
	}
	if out == nil {
		out = []BSONDoc{}
	}
	return out, cursorDoc.LookupInt64("id")
}

func drainCursorDocs(ctx context.Context, wc *WireConn, db string, initialReply BSONDoc, maxDocs int) ([]BSONDoc, error) {
	return drainCursorDocsWithReadPref(ctx, wc, db, "", initialReply, maxDocs, mongoDefaultBatchSize)
}

func drainCursorDocsWithReadPref(
	ctx context.Context,
	wc *WireConn,
	db string,
	readPref string,
	initialReply BSONDoc,
	maxDocs int,
	batchSizeCap int,
) ([]BSONDoc, error) {
	cursorDoc, ok := initialReply.LookupDoc("cursor")
	if !ok {
		return []BSONDoc{}, nil
	}
	if batchSizeCap <= 0 {
		batchSizeCap = mongoDefaultBatchSize
	}

	var out []BSONDoc
	appendBatch := func(batch BSONArray) {
		for _, item := range batch {
			if len(out) >= maxDocs {
				break
			}
			if d, ok := item.(BSONDoc); ok {
				out = append(out, d)
			}
		}
	}

	if firstBatch, ok := cursorDoc.LookupArray("firstBatch"); ok {
		appendBatch(firstBatch)
	}

	cursorID := cursorDoc.LookupInt64("id")
	ns := cursorDoc.LookupString("ns")
	nsDB, collName, hasDot := strings.Cut(ns, ".")
	cursorDB := db
	if hasDot && nsDB != "" {
		cursorDB = nsDB
	}

	defer func() {
		if cursorID != 0 && collName != "" && !wc.Broken() {
			killCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			_, _ = wc.RunCommand(killCtx, cursorDB, BSONDoc{
				{Key: "killCursors", Value: collName},
				{Key: "cursors", Value: BSONArray{cursorID}},
			})
			cancel()
		}
	}()

	for cursorID != 0 && len(out) < maxDocs && collName != "" {
		rem := maxDocs - len(out)
		if rem > batchSizeCap {
			rem = batchSizeCap
		}
		gmCmd := BSONDoc{
			{Key: "getMore", Value: cursorID},
			{Key: "collection", Value: collName},
			{Key: "batchSize", Value: int32(rem)},
		}
		gmReply, err := wc.RunCommandWithReadPref(ctx, cursorDB, readPref, gmCmd)
		if err != nil {
			return out, err
		}
		nextCur, ok := gmReply.LookupDoc("cursor")
		if !ok {
			cursorID = 0
			break
		}
		cursorID = nextCur.LookupInt64("id")
		if nextBatch, ok := nextCur.LookupArray("nextBatch"); ok {
			if len(nextBatch) == 0 && cursorID == 0 {
				break
			}
			appendBatch(nextBatch)
		} else {
			break
		}
	}

	if out == nil {
		out = []BSONDoc{}
	}
	return out, nil
}

func ensureDocID(doc BSONDoc) (BSONDoc, any) {
	if existing, ok := doc.Lookup("_id"); ok {
		return doc, existing
	}
	oid := NewObjectID()
	withID := make(BSONDoc, 0, len(doc)+1)
	withID = append(withID, BSONElem{Key: "_id", Value: oid})
	withID = append(withID, doc...)
	return withID, oid
}

func checkWriteErrors(reply BSONDoc) error {
	if wErrs, ok := reply.LookupArray("writeErrors"); ok && len(wErrs) > 0 {
		if first, ok := wErrs[0].(BSONDoc); ok {
			code := first.LookupInt64("code")
			msg := first.LookupString("errmsg")
			errCode := "WRITE_ERROR"
			if code == 11000 {
				errCode = "DUPLICATE_KEY"
			}
			return &MongoError{
				Code:       errCode,
				ServerCode: code,
				Message:    nonEmptyStr(msg, "MongoDB write error (#"+strconv.FormatInt(code, 10)+")"),
			}
		}
	}
	if wcErr, ok := reply.LookupDoc("writeConcernError"); ok {
		return &MongoError{
			Code:       "WRITE_CONCERN_ERROR",
			ServerCode: wcErr.LookupInt64("code"),
			Message:    nonEmptyStr(wcErr.LookupString("errmsg"), "write concern failed"),
		}
	}
	return nil
}

func nonEmptyStr(s, fallback string) string {
	if strings.TrimSpace(s) == "" {
		return fallback
	}
	return s
}
