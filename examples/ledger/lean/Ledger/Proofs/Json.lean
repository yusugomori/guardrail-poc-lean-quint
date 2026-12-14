import Ledger.Json
import Ledger.Spec.Statements
/-! `DecodeRoundTrip`: the oracle's decoder inverts the reference encoder, field by field. -/
namespace Ledger.Proofs.JsonRT
open Ledger.Json

theorem decList_encList {α : Type} (d : Lean.Json → Except String α) (e : α → Lean.Json)
    (h : ∀ x, d (e x) = .ok x) (l : List α) : decList d (encList e l) = .ok l := by
  simp only [decList, encList]
  induction l with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.map_cons, List.mapM_cons, h, ih]
    rfl

theorem balanceRow_rt (r : String × Int) : balanceRowFromJson (balanceRowToJson r) = .ok r := by
  rfl

theorem decStatus_rt (s : Status) : decStatus (.str (statusName s)) = .ok s := by
  cases s <;> rfl

theorem holdRow_rt (r : String × Hold) : holdRowFromJson (holdRowToJson r) = .ok r := by
  obtain ⟨k, src, dst, amount, fee, exp, st⟩ := r
  cases st <;> rfl

theorem state_rt (s : State) : stateFromJson (stateToJson s) = .ok s := by
  obtain ⟨now, fp, bs, hs⟩ := s
  have hb : field (decList balanceRowFromJson) "balances" (stateToJson ⟨now, fp, bs, hs⟩) = .ok bs := by
    show withContext "balances" (decList balanceRowFromJson (encList balanceRowToJson bs)) = .ok bs
    rw [decList_encList _ _ balanceRow_rt]; rfl
  have hh : field (decList holdRowFromJson) "holds" (stateToJson ⟨now, fp, bs, hs⟩) = .ok hs := by
    show withContext "holds" (decList holdRowFromJson (encList holdRowToJson hs)) = .ok hs
    rw [decList_encList _ _ holdRow_rt]; rfl
  simp only [stateFromJson, hb, hh]
  rfl

theorem op_rt (o : Op) : opFromJson (opToJson o) = .ok o := by
  cases o <;> rfl

theorem resp_rt (r : Resp) : respFromJson (respToJson r) = .ok r := by
  cases r with
  | ok => rfl
  | replayed => rfl
  | rejected x => cases x <;> rfl

theorem case_rt (c : Case) : instFromJsonCase.fromJson? (caseToJson c) = .ok c := by
  obtain ⟨pre, op, resp, post⟩ := c
  have h1 : field stateFromJson "pre" (caseToJson ⟨pre, op, resp, post⟩) = .ok pre := by
    show withContext "pre" (stateFromJson (stateToJson pre)) = .ok pre
    rw [state_rt]; rfl
  have h2 : field opFromJson "op" (caseToJson ⟨pre, op, resp, post⟩) = .ok op := by
    show withContext "op" (opFromJson (opToJson op)) = .ok op
    rw [op_rt]; rfl
  have h3 : field respFromJson "resp" (caseToJson ⟨pre, op, resp, post⟩) = .ok resp := by
    show withContext "resp" (respFromJson (respToJson resp)) = .ok resp
    rw [resp_rt]; rfl
  have h4 : field stateFromJson "post" (caseToJson ⟨pre, op, resp, post⟩) = .ok post := by
    show withContext "post" (stateFromJson (stateToJson post)) = .ok post
    rw [state_rt]; rfl
  show caseFromJson _ = _
  simp only [caseFromJson, h1, h2, h3, h4]
  rfl

end Ledger.Proofs.JsonRT

namespace Ledger.Proofs

theorem DecodeRoundTrip : Stmt.DecodeRoundTrip Json.instFromJsonCase Json.caseToJson :=
  JsonRT.case_rt

end Ledger.Proofs
