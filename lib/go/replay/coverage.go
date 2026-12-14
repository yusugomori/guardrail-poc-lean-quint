package replay

import (
	"fmt"
	"sort"
	"strings"
	"sync"
	"testing"
)

// Coverage is a histogram of transition labels (e.g. "Commit:ok",
// "Expire:rejected(NotYetExpired)") plus the number of transitions recorded.
// It makes "the traces replayed cleanly" falsifiable: a replay over a thin
// or degenerate trace set passes trivially, a coverage requirement does not.
// The labels are supplied by the application (see Options.Label); the
// package attaches no meaning to them. Safe for concurrent use.
type Coverage struct {
	mu          sync.Mutex
	transitions int
	counts      map[string]int
}

// NewCoverage returns an empty histogram.
func NewCoverage() *Coverage { return &Coverage{counts: map[string]int{}} }

// Record counts one transition carrying labels (a label repeated within one
// call is counted once).
func (c *Coverage) Record(labels ...string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.counts == nil {
		c.counts = map[string]int{}
	}
	c.transitions++
	seen := make(map[string]bool, len(labels))
	for _, l := range labels {
		if !seen[l] {
			seen[l] = true
			c.counts[l]++
		}
	}
}

// Transitions returns the number of recorded transitions.
func (c *Coverage) Transitions() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.transitions
}

// Count returns how many transitions carried label.
func (c *Coverage) Count(label string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.counts[label]
}

// Counts returns a copy of the histogram.
func (c *Coverage) Counts() map[string]int {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make(map[string]int, len(c.counts))
	for k, v := range c.counts {
		out[k] = v
	}
	return out
}

// Missing returns the labels of want that were never recorded, in order.
func (c *Coverage) Missing(want ...string) []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	var out []string
	for _, l := range want {
		if c.counts[l] == 0 {
			out = append(out, l)
		}
	}
	return out
}

// Check returns an error unless at least minTransitions transitions were
// recorded and every label of want was recorded at least once.
func (c *Coverage) Check(minTransitions int, want ...string) error {
	var problems []string
	if n := c.Transitions(); n < minTransitions {
		problems = append(problems, fmt.Sprintf("%d transitions, want >= %d", n, minTransitions))
	}
	if m := c.Missing(want...); len(m) > 0 {
		problems = append(problems, "never covered: "+strings.Join(m, ", "))
	}
	if len(problems) == 0 {
		return nil
	}
	return fmt.Errorf("coverage: %s\nhistogram: %s", strings.Join(problems, "; "), c)
}

// Require fails t (t.Error, with the histogram) if Check fails, and logs
// the histogram otherwise.
func (c *Coverage) Require(t testing.TB, minTransitions int, want ...string) {
	t.Helper()
	if err := c.Check(minTransitions, want...); err != nil {
		t.Error(err)
		return
	}
	t.Logf("coverage: %s", c)
}

// String renders "<n> transitions; label=count, ..." with labels sorted.
func (c *Coverage) String() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	ks := make([]string, 0, len(c.counts))
	for k := range c.counts {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	parts := make([]string, len(ks))
	for i, k := range ks {
		parts[i] = fmt.Sprintf("%s=%d", k, c.counts[k])
	}
	return fmt.Sprintf("%d transitions; %s", c.transitions, strings.Join(parts, ", "))
}
