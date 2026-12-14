/-!
# Named Boolean checks

A checker is a list of named Boolean checks. The oracle reports the names of the failed ones.
-/
namespace Guardrail

/-- A list of `(name, passed?)` pairs. -/
abbrev Checks := List (String × Bool)

/-- Names of the checks that did not pass, in order. -/
def failures (cs : Checks) : List String := (cs.filter (fun c => !c.2)).map (·.1)

theorem failures_eq_nil_iff (cs : Checks) : failures cs = [] ↔ ∀ c ∈ cs, c.2 = true := by
  induction cs with
  | nil => simp [failures]
  | cons c cs ih =>
    rcases c with ⟨n, b⟩
    cases b <;> simp_all [failures]

theorem mem_failures {n : String} {cs : Checks} : n ∈ failures cs ↔ (n, false) ∈ cs := by
  simp only [failures, List.mem_map, List.mem_filter]
  constructor
  · rintro ⟨⟨m, b⟩, ⟨h, hb⟩, rfl⟩
    cases b
    · exact h
    · simp at hb
  · intro h
    exact ⟨(n, false), ⟨h, rfl⟩, rfl⟩

theorem failures_append (a b : Checks) : failures (a ++ b) = failures a ++ failures b := by
  simp [failures, List.filter_append]

end Guardrail
