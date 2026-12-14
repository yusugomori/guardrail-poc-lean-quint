package harness

import (
	"strings"
	"testing"
)

// An empty oracle batch, or counts that disagree, must fail: the oracle
// client accepts zero cases without running the oracle.
func TestCountError(t *testing.T) {
	if err := CountError(3000, 3000, 3000); err != nil {
		t.Errorf("matching counts: %v", err)
	}
	for _, c := range []struct {
		want, sent, got int
		msg             string
	}{
		{0, 0, 0, "no cases"},
		{5, 0, 0, "no cases"},
		{3000, 2999, 2999, "2999 cases sent, but the caller counted 3000"},
		{3000, 3000, 2999, "2999 results for 3000 cases"},
		{3000, 3000, 0, "0 results for 3000 cases"},
	} {
		err := CountError(c.want, c.sent, c.got)
		if err == nil || !strings.Contains(err.Error(), c.msg) {
			t.Errorf("CountError(%d, %d, %d) = %v, want %q", c.want, c.sent, c.got, err, c.msg)
		}
	}
}
