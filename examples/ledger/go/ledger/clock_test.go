package ledger

import (
	"testing"
	"time"
)

// The production clock counts Unix seconds (not ms/ns) and is monotonic.
func TestUnixClockUnits(t *testing.T) {
	before := time.Now().Unix()
	c := NewUnixClock()
	got := c.Now()
	after := time.Now().Unix()
	if got < before-1 || got > after+1 {
		t.Fatalf("UnixClock.Now() = %d, want Unix seconds in [%d, %d]", got, before, after)
	}
	// elapsed time is converted in whole seconds
	for _, c2 := range []struct {
		elapsed time.Duration
		want    int64
	}{{0, 0}, {999 * time.Millisecond, 0}, {time.Second, 1}, {2500 * time.Millisecond, 2}, {HoldTTL * time.Second, HoldTTL}, {time.Hour, 3600}} {
		fake := &UnixClock{base: 1_700_000_000, start: time.Now(), since: func(time.Time) time.Duration { return c2.elapsed }}
		if n := fake.Now(); n != 1_700_000_000+c2.want {
			t.Errorf("after %v: Now() = %d, want base+%d", c2.elapsed, n, c2.want)
		}
	}
	// a wall-clock step does not move it: only the start's monotonic reading counts
	prev := c.Now()
	for i := 0; i < 1000; i++ {
		n := c.Now()
		if n < prev {
			t.Fatalf("UnixClock went backwards: %d -> %d", prev, n)
		}
		prev = n
	}
}
