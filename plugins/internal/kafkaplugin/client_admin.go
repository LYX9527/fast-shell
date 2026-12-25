package kafkaplugin

import (
	"context"
	"encoding/json"
	"github.com/twmb/franz-go/pkg/kadm"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
)

// ============================================================================
// Structured Admin & Producer Operations (Shared by Single-Shot & --daemon)
// ============================================================================

type BrokerNodeInfo struct {
	NodeID string `json:"nodeId"`
	Host   string `json:"host"`
	Port   string `json:"port"`
	Rack   string `json:"rack"`
}

type HealthResult struct {
	ClusterID    string           `json:"clusterId"`
	ControllerID string           `json:"controllerId"`
	Brokers      []BrokerNodeInfo `json:"brokers"`
}

type TopicItem struct {
	Name     string `json:"name"`
	Internal bool   `json:"internal"`
}

type TopicListResult struct {
	Topics  []TopicItem `json:"topics"`
	Limited bool        `json:"limited"`
}

type PartitionDetail struct {
	Partition   int32  `json:"partition"`
	Leader      string `json:"leader"`
	Replicas    string `json:"replicas"`
	ISR         string `json:"isr"`
	StartOffset int64  `json:"startOffset"`
	EndOffset   int64  `json:"endOffset"`
}

type ConfigItem struct {
	Key       string `json:"key"`
	Value     string `json:"value"`
	Source    string `json:"source"`
	Sensitive bool   `json:"sensitive"`
}

type GroupSummaryItem struct {
	GroupID string `json:"groupId"`
	State   string `json:"state"`
}

type GroupListResult struct {
	Groups  []GroupSummaryItem `json:"groups"`
	Limited bool               `json:"limited"`
}

type GroupMemberItem struct {
	MemberID   string `json:"memberId"`
	ClientID   string `json:"clientId"`
	ClientHost string `json:"clientHost"`
	Assigned   string `json:"assigned"`
}

type GroupOffsetItem struct {
	Topic     string `json:"topic"`
	Partition int32  `json:"partition"`
	Committed string `json:"committed"`
	EndOffset string `json:"endOffset"`
	Lag       string `json:"lag"`
}

type GroupDetailResult struct {
	GroupID string            `json:"groupId"`
	State   string            `json:"state"`
	Members []GroupMemberItem `json:"members"`
	Offsets []GroupOffsetItem `json:"offsets"`
}

type ResetPartitionOffsetItem struct {
	Partition int32 `json:"partition"`
	Offset    int64 `json:"offset"`
	EndOffset int64 `json:"endOffset"`
	Lag       int64 `json:"lag"`
}

type ResetGroupOffsetsResult struct {
	Group      string                     `json:"group"`
	Topic      string                     `json:"topic"`
	Mode       string                     `json:"mode"`
	Partitions []ResetPartitionOffsetItem `json:"partitions"`
}

type AlterConfigEntry struct {
	Key    string  `json:"key"`
	Name   string  `json:"name,omitempty"`
	Value  *string `json:"value"`
	Delete bool    `json:"delete,omitempty"`
}

type AlterTopicConfigsResult struct {
	Topic       string `json:"topic"`
	UpdatedKeys int    `json:"updatedKeys"`
}

type CreatePartitionsResult struct {
	Topic              string `json:"topic"`
	PreviousPartitions int    `json:"previousPartitions"`
	TotalPartitions    int    `json:"totalPartitions"`
}

type ProducedRecordResult struct {
	Topic       string `json:"topic"`
	Partition   int32  `json:"partition"`
	Offset      int64  `json:"offset"`
	TimestampMs int64  `json:"timestampMs"`
}

func execHealth(ctx context.Context, adm *kadm.Client) (*HealthResult, error) {
	meta, err := adm.BrokerMetadata(ctx)
	if err != nil {
		return nil, err
	}
	if err := CheckSize(len(meta.Brokers), MaxRows-1); err != nil {
		return nil, err
	}
	ctrl := ""
	if meta.Controller >= 0 {
		ctrl = strconv.Itoa(int(meta.Controller))
	}
	brokers := make([]BrokerNodeInfo, 0, len(meta.Brokers))
	for _, b := range meta.Brokers {
		nodeID := ""
		if b.NodeID >= 0 {
			nodeID = strconv.Itoa(int(b.NodeID))
		}
		rack := ""
		if b.Rack != nil {
			rack = *b.Rack
		}
		brokers = append(brokers, BrokerNodeInfo{
			NodeID: nodeID,
			Host:   b.Host,
			Port:   strconv.Itoa(int(b.Port)),
			Rack:   rack,
		})
	}
	return &HealthResult{
		ClusterID:    meta.Cluster,
		ControllerID: ctrl,
		Brokers:      brokers,
	}, nil
}

func execTopics(ctx context.Context, adm *kadm.Client) (*TopicListResult, error) {
	topics, err := adm.ListTopicsWithInternal(ctx)
	if err != nil {
		return nil, err
	}
	items := make([]TopicItem, 0, len(topics))
	for _, t := range topics {
		if t.Err != nil {
			continue
		}
		items = append(items, TopicItem{Name: t.Topic, Internal: t.IsInternal})
	}
	sort.Slice(items, func(i, j int) bool { return items[i].Name < items[j].Name })
	limited := false
	if len(items) > MaxRows-1 {
		items = items[:MaxRows-1]
		limited = true
	}
	return &TopicListResult{Topics: items, Limited: limited}, nil
}

func execTopicPartitions(ctx context.Context, adm *kadm.Client, rawTopic string) ([]PartitionDetail, error) {
	tName, err := ValidateTopicName(rawTopic)
	if err != nil {
		return nil, err
	}
	td, err := describeExistingTopic(ctx, adm, tName)
	if err != nil {
		return nil, err
	}
	if err := CheckSize(len(td.Partitions), MaxPartitions); err != nil {
		return nil, err
	}
	starts, err := adm.ListStartOffsets(ctx, tName)
	if err != nil {
		return nil, err
	}
	if err := starts.Error(); err != nil {
		return nil, err
	}
	ends, err := adm.ListEndOffsets(ctx, tName)
	if err != nil {
		return nil, err
	}
	if err := ends.Error(); err != nil {
		return nil, err
	}
	parts := td.Partitions.Sorted()
	out := make([]PartitionDetail, 0, len(parts))
	for _, p := range parts {
		if p.Err != nil {
			return nil, p.Err
		}
		leader := ""
		if p.Leader >= 0 {
			leader = strconv.Itoa(int(p.Leader))
		}
		st, _ := starts.Lookup(tName, p.Partition)
		en, _ := ends.Lookup(tName, p.Partition)
		out = append(out, PartitionDetail{
			Partition:   p.Partition,
			Leader:      leader,
			Replicas:    joinInt32s(p.Replicas),
			ISR:         joinInt32s(p.ISR),
			StartOffset: st.Offset,
			EndOffset:   en.Offset,
		})
	}
	return out, nil
}

func execTopicConfigs(ctx context.Context, adm *kadm.Client, rawTopic string) ([]ConfigItem, error) {
	tName, err := ValidateTopicName(rawTopic)
	if err != nil {
		return nil, err
	}
	res, err := adm.DescribeTopicConfigs(ctx, tName)
	if err != nil {
		return nil, err
	}
	rc, err := res.On(tName, nil)
	if err != nil {
		return nil, err
	}
	if rc.Err != nil {
		return nil, rc.Err
	}
	if err := CheckSize(len(rc.Configs), MaxRows); err != nil {
		return nil, err
	}
	out := make([]ConfigItem, 0, len(rc.Configs))
	for _, entry := range rc.Configs {
		val := ""
		if !entry.Sensitive && entry.Value != nil {
			val = *entry.Value
		}
		out = append(out, ConfigItem{
			Key:       entry.Key,
			Value:     val,
			Source:    entry.Source.String(),
			Sensitive: entry.Sensitive,
		})
	}
	return out, nil
}

func execGroups(ctx context.Context, adm *kadm.Client) (*GroupListResult, error) {
	groups, err := adm.ListGroups(ctx)
	if err != nil {
		return nil, err
	}
	items := make([]GroupSummaryItem, 0, len(groups))
	for _, g := range groups {
		items = append(items, GroupSummaryItem{GroupID: g.Group, State: g.State})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].GroupID != items[j].GroupID {
			return items[i].GroupID < items[j].GroupID
		}
		return items[i].State < items[j].State
	})
	limited := false
	if len(items) > MaxRows-1 {
		items = items[:MaxRows-1]
		limited = true
	}
	return &GroupListResult{Groups: items, Limited: limited}, nil
}

func execGroupDetail(ctx context.Context, adm *kadm.Client, rawGroup string) (*GroupDetailResult, error) {
	gID, err := ValidateGroupName(rawGroup)
	if err != nil {
		return nil, err
	}
	descMap, err := adm.DescribeGroups(ctx, gID)
	if err != nil {
		return nil, err
	}
	dg, ok := descMap[gID]
	if !ok {
		return nil, Fail("GROUP_NOT_FOUND")
	}
	if dg.Err != nil {
		return nil, dg.Err
	}
	if dg.State == "Dead" {
		return nil, Fail("GROUP_NOT_FOUND")
	}

	committedResp, err := adm.FetchOffsets(ctx, gID)
	if err != nil {
		return nil, err
	}
	if err := committedResp.Error(); err != nil {
		return nil, err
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
		return nil, err
	}
	if err := CheckSize(len(dg.Members), MaxRows); err != nil {
		return nil, err
	}

	members := make([]GroupMemberItem, 0, len(dg.Members))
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
			return nil, err
		}
		if err := CheckSize(len(allParts), MaxPartitions); err != nil {
			return nil, err
		}
		sort.Strings(assignedNames)
		members = append(members, GroupMemberItem{
			MemberID:   m.MemberID,
			ClientID:   m.ClientID,
			ClientHost: strings.TrimPrefix(m.ClientHost, "/"),
			Assigned:   strings.Join(assignedNames, ","),
		})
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
		if ends, err := adm.ListEndOffsets(ctx, topicNames...); err == nil {
			ends.Each(func(o kadm.ListedOffset) {
				if o.Err == nil && o.Offset >= 0 {
					endOffsets[tpKey{topic: o.Topic, part: o.Partition}] = o.Offset
				}
			})
		}
	}

	offsets := make([]GroupOffsetItem, 0, len(orderedParts))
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
		offsets = append(offsets, GroupOffsetItem{
			Topic:     k.topic,
			Partition: k.part,
			Committed: cStr,
			EndOffset: eStr,
			Lag:       lagStr,
		})
	}

	return &GroupDetailResult{
		GroupID: gID,
		State:   dg.State,
		Members: members,
		Offsets: offsets,
	}, nil
}

func execResetGroupOffsets(
	ctx context.Context,
	adm *kadm.Client,
	rawGroup string,
	rawTopic string,
	selectedPartitions []int32,
	mode string,
	point int64,
	writeStarted *atomic.Bool,
) (*ResetGroupOffsetsResult, error) {
	group, err := ValidateGroupName(rawGroup)
	if err != nil {
		return nil, err
	}
	topic, err := ValidateTopicName(rawTopic)
	if err != nil {
		return nil, err
	}
	mode = strings.ToLower(strings.TrimSpace(mode))
	switch mode {
	case "earliest", "latest", "offset", "time":
	default:
		return nil, Fail("INVALID_REQUEST")
	}
	if (mode == "offset" || mode == "time") && point < 0 {
		return nil, Fail("INVALID_REQUEST")
	}

	td, err := describeExistingTopic(ctx, adm, topic)
	if err != nil {
		return nil, err
	}
	existingParts := make(map[int32]bool, len(td.Partitions))
	for _, p := range td.Partitions {
		existingParts[p.Partition] = true
	}

	var targetParts []int32
	if len(selectedPartitions) == 0 {
		for _, p := range td.Partitions.Sorted() {
			targetParts = append(targetParts, p.Partition)
		}
	} else {
		seen := make(map[int32]bool, len(selectedPartitions))
		for _, p := range selectedPartitions {
			if !existingParts[p] {
				return nil, Fail("INVALID_REQUEST")
			}
			if !seen[p] {
				seen[p] = true
				targetParts = append(targetParts, p)
			}
		}
		sort.Slice(targetParts, func(i, j int) bool { return targetParts[i] < targetParts[j] })
	}
	if len(targetParts) == 0 {
		return nil, Fail("TOPIC_NOT_FOUND")
	}

	// Ensure consumer group does not currently have active members consuming this topic
	if descMap, err := adm.DescribeGroups(ctx, group); err == nil {
		if dg, ok := descMap[group]; ok && dg.Err == nil && len(dg.Members) > 0 {
			return nil, Fail("GROUP_NOT_EMPTY")
		}
	}

	starts, err := adm.ListStartOffsets(ctx, topic)
	if err != nil {
		return nil, err
	}
	if err := starts.Error(); err != nil {
		return nil, err
	}
	ends, err := adm.ListEndOffsets(ctx, topic)
	if err != nil {
		return nil, err
	}
	if err := ends.Error(); err != nil {
		return nil, err
	}

	var timeOffsets kadm.ListedOffsets
	if mode == "time" {
		timeOffsets, err = adm.ListOffsetsAfterMilli(ctx, point, topic)
		if err != nil {
			return nil, err
		}
		if err := timeOffsets.Error(); err != nil {
			return nil, err
		}
	}

	toCommit := make(kadm.Offsets)
	items := make([]ResetPartitionOffsetItem, 0, len(targetParts))

	for _, part := range targetParts {
		st, _ := starts.Lookup(topic, part)
		en, _ := ends.Lookup(topic, part)
		var targetOffset int64
		switch mode {
		case "earliest":
			targetOffset = st.Offset
		case "latest":
			targetOffset = en.Offset
		case "offset":
			targetOffset = point
			if targetOffset < st.Offset {
				targetOffset = st.Offset
			}
			if targetOffset > en.Offset {
				targetOffset = en.Offset
			}
		case "time":
			to, ok := timeOffsets.Lookup(topic, part)
			if !ok || to.Offset < 0 {
				targetOffset = en.Offset
			} else {
				targetOffset = to.Offset
			}
		}
		toCommit.AddOffset(topic, part, targetOffset, -1)
		lag := en.Offset - targetOffset
		if lag < 0 {
			lag = 0
		}
		items = append(items, ResetPartitionOffsetItem{
			Partition: part,
			Offset:    targetOffset,
			EndOffset: en.Offset,
			Lag:       lag,
		})
	}

	if writeStarted != nil {
		writeStarted.Store(true)
	}
	commitResp, err := adm.CommitOffsets(ctx, group, toCommit)
	if err != nil {
		return nil, err
	}
	if err := commitResp.Error(); err != nil {
		return nil, err
	}

	return &ResetGroupOffsetsResult{
		Group:      group,
		Topic:      topic,
		Mode:       mode,
		Partitions: items,
	}, nil
}

func ParseAlterTopicConfigsJSON(rawJSON string) ([]kadm.AlterConfig, error) {
	trimmed := strings.TrimSpace(rawJSON)
	if trimmed == "" {
		return nil, Fail("INVALID_REQUEST")
	}

	var out []kadm.AlterConfig
	if strings.HasPrefix(trimmed, "[") {
		var entries []AlterConfigEntry
		if err := json.Unmarshal([]byte(trimmed), &entries); err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		if len(entries) == 0 || len(entries) > 256 {
			return nil, Fail("INVALID_REQUEST")
		}
		for _, e := range entries {
			name := strings.TrimSpace(e.Key)
			if name == "" {
				name = strings.TrimSpace(e.Name)
			}
			if name == "" || HasControls(name) {
				return nil, Fail("INVALID_REQUEST")
			}
			if e.Delete || e.Value == nil {
				out = append(out, kadm.AlterConfig{
					Op:   kadm.DeleteConfig,
					Name: name,
				})
			} else {
				v := *e.Value
				out = append(out, kadm.AlterConfig{
					Op:    kadm.SetConfig,
					Name:  name,
					Value: &v,
				})
			}
		}
		return out, nil
	}

	if strings.HasPrefix(trimmed, "{") {
		var kv map[string]*string
		if err := json.Unmarshal([]byte(trimmed), &kv); err != nil {
			return nil, Fail("INVALID_REQUEST")
		}
		if len(kv) == 0 || len(kv) > 256 {
			return nil, Fail("INVALID_REQUEST")
		}
		keys := make([]string, 0, len(kv))
		for k := range kv {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			name := strings.TrimSpace(k)
			if name == "" || HasControls(name) {
				return nil, Fail("INVALID_REQUEST")
			}
			valPtr := kv[k]
			if valPtr == nil {
				out = append(out, kadm.AlterConfig{
					Op:   kadm.DeleteConfig,
					Name: name,
				})
			} else {
				v := *valPtr
				out = append(out, kadm.AlterConfig{
					Op:    kadm.SetConfig,
					Name:  name,
					Value: &v,
				})
			}
		}
		return out, nil
	}

	return nil, Fail("INVALID_REQUEST")
}

func execAlterTopicConfigs(
	ctx context.Context,
	adm *kadm.Client,
	rawTopic string,
	configs []kadm.AlterConfig,
	writeStarted *atomic.Bool,
) (*AlterTopicConfigsResult, error) {
	topic, err := ValidateTopicName(rawTopic)
	if err != nil {
		return nil, err
	}
	if len(configs) == 0 || len(configs) > 256 {
		return nil, Fail("INVALID_REQUEST")
	}
	if _, err := describeExistingTopic(ctx, adm, topic); err != nil {
		return nil, err
	}
	if writeStarted != nil {
		writeStarted.Store(true)
	}
	resps, err := adm.AlterTopicConfigs(ctx, configs, topic)
	if err != nil {
		return nil, err
	}
	rc, err := resps.On(topic, nil)
	if err != nil {
		return nil, err
	}
	if rc.Err != nil {
		return nil, rc.Err
	}
	return &AlterTopicConfigsResult{
		Topic:       topic,
		UpdatedKeys: len(configs),
	}, nil
}

func execCreatePartitions(
	ctx context.Context,
	adm *kadm.Client,
	rawTopic string,
	totalPartitions int,
	writeStarted *atomic.Bool,
) (*CreatePartitionsResult, error) {
	topic, err := ValidateTopicName(rawTopic)
	if err != nil {
		return nil, err
	}
	if totalPartitions < 1 || totalPartitions > MaxPartitions {
		return nil, Fail("INVALID_REQUEST")
	}
	td, err := describeExistingTopic(ctx, adm, topic)
	if err != nil {
		return nil, err
	}
	current := len(td.Partitions)
	if totalPartitions <= current {
		return nil, Fail("INVALID_CONFIGURATION")
	}
	addCount := totalPartitions - current
	if writeStarted != nil {
		writeStarted.Store(true)
	}
	resps, err := adm.CreatePartitions(ctx, addCount, topic)
	if err != nil {
		return nil, err
	}
	if err := resps.Error(); err != nil {
		return nil, err
	}
	return &CreatePartitionsResult{
		Topic:              topic,
		PreviousPartitions: current,
		TotalPartitions:    totalPartitions,
	}, nil
}
