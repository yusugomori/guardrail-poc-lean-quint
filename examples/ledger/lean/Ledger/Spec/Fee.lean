import Ledger.Spec.Types
/-!
# Fee  [HUMAN-OWNED SPEC, DESIGN §4.2]

`fee(a) = min(FEE_CAP, ceil(a * FEE_BPS / FEE_DENOM))`. Only used for `1 ≤ a ≤ MAX_AMOUNT`
(the spec validates the amount before computing the fee). For positive numerators
`(x + FEE_DENOM - 1) / FEE_DENOM` is the ceiling of `x / FEE_DENOM`.
-/
namespace Ledger

def fee (a : Int) : Int := min FEE_CAP ((a * FEE_BPS + (FEE_DENOM - 1)) / FEE_DENOM)

end Ledger
