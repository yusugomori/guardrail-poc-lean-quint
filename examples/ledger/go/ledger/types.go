package ledger

// Outcome of an operation.
type Outcome string

const (
	OutcomeOK       Outcome = "ok"
	OutcomeReplayed Outcome = "replayed"
	OutcomeRejected Outcome = "rejected"
)

// Reason of a rejection ("" when not rejected).
type Reason string

const (
	KeyConflict       Reason = "KeyConflict"
	InvalidAmount     Reason = "InvalidAmount"
	UnknownAccount    Reason = "UnknownAccount"
	SameAccount       Reason = "SameAccount"
	InsufficientFunds Reason = "InsufficientFunds"
	UnknownKey        Reason = "UnknownKey"
	HoldNotActive     Reason = "HoldNotActive"
	NotYetExpired     Reason = "NotYetExpired"
)

// Reasons lists every rejection reason (DESIGN §4.4).
var Reasons = []Reason{KeyConflict, InvalidAmount, UnknownAccount, SameAccount,
	InsufficientFunds, UnknownKey, HoldNotActive, NotYetExpired}

// Status of a hold. Everything except Held is terminal.
type Status string

const (
	Held      Status = "Held"
	Committed Status = "Committed"
	Cancelled Status = "Cancelled"
	Expired   Status = "Expired"
)

// Valid reports whether s is one of the four statuses.
func (s Status) Valid() bool {
	switch s {
	case Held, Committed, Cancelled, Expired:
		return true
	}
	return false
}

// Hold is the reservation recorded under an idempotency key.
type Hold struct {
	Key, Src, Dst          string
	Amount, Fee, ExpiresAt int64
	Status                 Status
}

// Result of an operation. Hold is a copy of the affected hold for ok and
// replayed outcomes, nil for rejections.
type Result struct {
	Outcome Outcome
	Reason  Reason
	Hold    *Hold
}

// Snapshot is a deep copy of the service state.
type Snapshot struct {
	Now, FeePool int64
	Balances     map[string]int64
	Holds        map[string]Hold
}

func ok(h Hold) Result       { return Result{Outcome: OutcomeOK, Hold: &h} }
func replayed(h Hold) Result { return Result{Outcome: OutcomeReplayed, Hold: &h} }
func rejected(r Reason) Result {
	return Result{Outcome: OutcomeRejected, Reason: r}
}
