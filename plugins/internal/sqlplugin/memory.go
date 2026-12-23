package sqlplugin

import "sync/atomic"

const MaxRetainedBytes = 48 * 1024 * 1024

type RetainedMemory struct {
	used atomic.Int64
}

func (m *RetainedMemory) TryReserve(bytes int64) bool {
	if bytes <= 0 {
		return true
	}
	for {
		cur := m.used.Load()
		if cur+bytes > MaxRetainedBytes {
			return false
		}
		if m.used.CompareAndSwap(cur, cur+bytes) {
			return true
		}
	}
}

func (m *RetainedMemory) Release(bytes int64) {
	if bytes <= 0 {
		return
	}
	m.used.Add(-bytes)
}

func (m *RetainedMemory) Replace(oldBytes, newBytes int64) error {
	delta := newBytes - oldBytes
	if delta <= 0 {
		m.Release(-delta)
		return nil
	}
	if !m.TryReserve(delta) {
		return Reject(ErrBusy)
	}
	return nil
}
