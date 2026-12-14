package ledger

import (
	"errors"
	"fmt"
	"math"
	"sync"
	"time"
)

// Clock supplies the logical time "now".
//
// Contract: Now is non-negative (DESIGN §4.3, now >= 0), never decreases,
// and stays within the representable range [0, MaxTime], so that Tick and
// expiresAt = now + HoldTTL never overflow int64. NewChecked and Restore
// reject a clock that is outside the range when the service is created;
// ManualClock enforces it on creation (NewManualClock) and on every
// Advance; UnixClock stays inside it for the next ~2.9e11 years.
type Clock interface{ Now() int64 }

// MaxTime is the largest representable "now": the largest time at which
// Reserve can compute expiresAt = now + HoldTTL without int64 overflow.
const MaxTime int64 = math.MaxInt64 - HoldTTL

// ErrTimeRange reports a time outside [0, MaxTime].
var ErrTimeRange = errors.New("ledger: time outside the representable range [0, MaxTime]")

// InTimeRange reports whether t is in [0, MaxTime].
func InTimeRange(t int64) bool { return 0 <= t && t <= MaxTime }

func checkTime(what string, t int64) error {
	if !InTimeRange(t) {
		return fmt.Errorf("%w: %s is %d", ErrTimeRange, what, t)
	}
	return nil
}

// ManualClock is a test clock advanced explicitly (Tick = Advance(1)).
// The zero value starts at 0. Prefer NewManualClock, which checks the start
// time; a literal &ManualClock{T: n} is not checked until the service is
// created (NewChecked / Restore reject it if n is outside [0, MaxTime]).
type ManualClock struct {
	mu sync.Mutex
	T  int64
}

// NewManualClock returns a ManualClock at t, or ErrTimeRange if t is
// outside [0, MaxTime] (in particular if it is negative).
func NewManualClock(t int64) (*ManualClock, error) {
	if err := checkTime("ManualClock start", t); err != nil {
		return nil, err
	}
	return &ManualClock{T: t}, nil
}

// Now returns the current time.
func (c *ManualClock) Now() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.T
}

// Advance moves the clock forward by n >= 0. It panics if n < 0 (time never
// goes backwards) or if T+n would leave the representable range (exceed
// MaxTime), rather than wrapping.
func (c *ManualClock) Advance(n int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if n < 0 || c.T > MaxTime-n {
		panic("ledger: ManualClock.Advance out of range")
	}
	c.T += n
}

// UnixClock is the production clock: whole seconds (HOLD_TTL = 3 means three
// seconds), anchored at the Unix time of NewUnixClock and advanced by Go's
// monotonic clock, so wall-clock steps (NTP, manual changes) can never make
// "now" go backwards. Create it with NewUnixClock.
type UnixClock struct {
	base  int64                         // Unix seconds at start
	start time.Time                     // carries the monotonic reading
	since func(time.Time) time.Duration // time.Since (replaceable in tests)
}

// NewUnixClock returns a UnixClock starting at the current Unix second.
func NewUnixClock() *UnixClock {
	t := time.Now()
	return &UnixClock{base: t.Unix(), start: t, since: time.Since}
}

// Now returns base + whole seconds elapsed (monotonic) since NewUnixClock.
func (c *UnixClock) Now() int64 { return c.base + int64(c.since(c.start)/time.Second) }
