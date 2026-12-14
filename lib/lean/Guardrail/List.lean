/-!
# Generic list / association-list toolkit (core only, no Mathlib)

Association lists `List (α × β)` are used as finite maps in canonical form
(keys strictly ascending). This file provides:

* `Forall2` — pointwise relation between two lists (not in core);
* `sortedStrict` — Boolean "strictly ascending" check and its `Pairwise` characterisation;
* `lookup` / `keys` — map-style access with `DecidableEq` keys;
* `IsInsertion` / `isInsertionB` / `splitLt` — "insert a new key at its sorted position";
* sum lemmas: pointwise change of a single key under `Nodup` keys.

Nothing here knows about any application.
-/
set_option linter.unusedSectionVars false

namespace Guardrail

universe u v w

/-! ## Forall2 -/

/-- `Forall2 R l m`: `l` and `m` have the same length and are related pointwise by `R`. -/
inductive Forall2 {α : Type u} {β : Type v} (R : α → β → Prop) : List α → List β → Prop
  | nil : Forall2 R [] []
  | cons {a : α} {b : β} {l : List α} {m : List β} : R a b → Forall2 R l m → Forall2 R (a :: l) (b :: m)

/-- If `R` is the graph of a function `f`, then `Forall2 R l m` says exactly `m = l.map f`. -/
theorem forall2_iff_map {α : Type u} {β : Type v} {R : α → β → Prop} {f : α → β}
    (hR : ∀ a b, R a b ↔ b = f a) : ∀ {l : List α} {m : List β}, Forall2 R l m ↔ m = l.map f
  | [], [] => ⟨fun _ => rfl, fun _ => .nil⟩
  | [], _ :: _ => ⟨fun h => (by cases h), fun h => (by simp at h)⟩
  | _ :: _, [] => ⟨fun h => (by cases h), fun h => (by simp at h)⟩
  | a :: l, b :: m => by
    constructor
    · intro h
      cases h with
      | cons hab hlm => rw [List.map_cons, (hR a b).1 hab, (forall2_iff_map hR).1 hlm]
    · intro h
      simp only [List.map_cons, List.cons.injEq] at h
      exact .cons ((hR a b).2 h.1) ((forall2_iff_map hR).2 h.2)

/-! ## Strict total orders -/

/-- A strict total order on `α` (for `String` this is the byte-wise lexicographic order). -/
class StrictTotalOrder (α : Type u) [LT α] : Prop where
  irrefl : ∀ a : α, ¬ a < a
  trans : ∀ {a b c : α}, a < b → b < c → a < c
  trichotomy : ∀ a b : α, a < b ∨ a = b ∨ b < a

instance : StrictTotalOrder String where
  irrefl _ := Std.lt_irrefl
  trans h1 h2 := Std.lt_trans h1 h2
  trichotomy a b := by
    by_cases h : a < b
    · exact .inl h
    · by_cases he : a = b
      · exact .inr (.inl he)
      · exact .inr (.inr (Std.lt_of_le_of_ne (Std.not_lt.mp h) (Ne.symm he)))

section Order
variable {α : Type u} [LT α] [StrictTotalOrder α]

theorem lt_asymm' {a b : α} (h : a < b) : ¬ b < a :=
  fun h' => StrictTotalOrder.irrefl a (StrictTotalOrder.trans h h')

theorem ne_of_lt' {a b : α} (h : a < b) : a ≠ b :=
  fun e => StrictTotalOrder.irrefl a (e ▸ h)

theorem lt_of_not_lt_of_ne {a b : α} (h : ¬ a < b) (hne : a ≠ b) : b < a := by
  rcases StrictTotalOrder.trichotomy a b with h1 | h1 | h1
  · exact absurd h1 h
  · exact absurd h1 hne
  · exact h1

end Order

/-! ## sortedStrict -/

/-- `true` iff the list is strictly ascending (adjacent elements strictly increase). -/
def sortedStrict {α : Type u} [LT α] [DecidableRel (· < · : α → α → Prop)] : List α → Bool
  | a :: b :: l => decide (a < b) && sortedStrict (b :: l)
  | _ => true

section Sorted
variable {α : Type u} [LT α] [DecidableRel (· < · : α → α → Prop)] [StrictTotalOrder α]

theorem sortedStrict_iff_pairwise' : ∀ (l : List α), sortedStrict l = true ↔ l.Pairwise (· < ·)
  | [] => by simp [sortedStrict]
  | [a] => by simp [sortedStrict]
  | a :: b :: l => by
    have ih := sortedStrict_iff_pairwise' (b :: l)
    simp only [sortedStrict, Bool.and_eq_true, decide_eq_true_eq, ih]
    constructor
    · rintro ⟨hab, hbl⟩
      refine List.pairwise_cons.mpr ⟨?_, hbl⟩
      intro x hx
      rcases List.mem_cons.mp hx with rfl | hx
      · exact hab
      · exact StrictTotalOrder.trans hab ((List.pairwise_cons.mp hbl).1 x hx)
    · intro h
      exact ⟨(List.pairwise_cons.mp h).1 b (by simp), (List.pairwise_cons.mp h).2⟩

theorem sortedStrict_iff_pairwise {l : List α} : sortedStrict l = true ↔ l.Pairwise (· < ·) :=
  sortedStrict_iff_pairwise' l

theorem nodup_of_sortedStrict {l : List α} (h : sortedStrict l = true) : l.Nodup :=
  (sortedStrict_iff_pairwise.mp h).imp (fun hab => ne_of_lt' hab)

end Sorted

/-! ## Association lists: keys and lookup -/

/-- The keys of an association list, in order. -/
def keys {α : Type u} {β : Type v} (l : List (α × β)) : List α := l.map Prod.fst

/-- First value stored under key `k` (if any). -/
def lookup {α : Type u} {β : Type v} [DecidableEq α] (k : α) : List (α × β) → Option β
  | [] => none
  | p :: l => if p.1 = k then some p.2 else lookup k l

section Keys
variable {α : Type u} {β : Type v}

@[simp] theorem keys_nil : keys ([] : List (α × β)) = [] := rfl
@[simp] theorem keys_cons (p : α × β) (l : List (α × β)) : keys (p :: l) = p.1 :: keys l := rfl
@[simp] theorem keys_append (l m : List (α × β)) : keys (l ++ m) = keys l ++ keys m := by
  simp [keys]

theorem mem_keys_of_mem {p : α × β} {l : List (α × β)} (h : p ∈ l) : p.1 ∈ keys l :=
  List.mem_map_of_mem h

theorem mem_keys_iff {k : α} {l : List (α × β)} : k ∈ keys l ↔ ∃ v, (k, v) ∈ l := by
  simp [keys]

theorem keys_map_keep (g : α × β → β) (l : List (α × β)) :
    keys (l.map (fun p => (p.1, g p))) = keys l := by
  induction l with
  | nil => rfl
  | cons p l ih => simp [ih]

end Keys

section Lookup
variable {α : Type u} {β : Type v} [DecidableEq α]

@[simp] theorem lookup_nil (k : α) : lookup k ([] : List (α × β)) = none := rfl
theorem lookup_cons (k : α) (p : α × β) (l : List (α × β)) :
    lookup k (p :: l) = if p.1 = k then some p.2 else lookup k l := rfl

theorem lookup_eq_none_iff {k : α} : ∀ {l : List (α × β)}, lookup k l = none ↔ k ∉ keys l
  | [] => by simp
  | p :: l => by
    rw [lookup_cons]
    by_cases h : p.1 = k
    · simp [h]
    · simp only [h, ite_false, keys_cons, List.mem_cons, not_or]
      rw [lookup_eq_none_iff]
      exact ⟨fun hk => ⟨fun e => h e.symm, hk⟩, fun hk => hk.2⟩

theorem mem_of_lookup_eq_some {k : α} {v : β} : ∀ {l : List (α × β)}, lookup k l = some v → (k, v) ∈ l
  | [], h => by simp at h
  | p :: l, h => by
    rw [lookup_cons] at h
    by_cases hp : p.1 = k
    · simp only [hp, ite_true, Option.some.injEq] at h
      subst h; subst hp; simp
    · simp only [hp, ite_false] at h
      exact List.mem_cons_of_mem _ (mem_of_lookup_eq_some h)

theorem lookup_eq_some_of_mem {k : α} {v : β} :
    ∀ {l : List (α × β)}, (keys l).Nodup → (k, v) ∈ l → lookup k l = some v
  | [], _, h => by simp at h
  | p :: l, hnd, h => by
    rw [keys_cons, List.nodup_cons] at hnd
    rw [lookup_cons]
    rcases List.mem_cons.mp h with rfl | h
    · simp
    · have hne : p.1 ≠ k := fun e => hnd.1 (e ▸ mem_keys_of_mem h)
      simp only [hne, ite_false]
      exact lookup_eq_some_of_mem hnd.2 h

/-- Under `Nodup` keys, `lookup k l = some v` iff `(k, v) ∈ l`. -/
theorem lookup_eq_some_iff {k : α} {v : β} {l : List (α × β)} (hnd : (keys l).Nodup) :
    lookup k l = some v ↔ (k, v) ∈ l :=
  ⟨mem_of_lookup_eq_some, lookup_eq_some_of_mem hnd⟩

theorem lookup_isSome_iff {k : α} {l : List (α × β)} : (lookup k l).isSome ↔ k ∈ keys l := by
  rw [← Decidable.not_iff_not, Bool.not_eq_true, Option.isSome_eq_false_iff, Option.isNone_iff_eq_none,
    lookup_eq_none_iff]

theorem exists_lookup_of_mem_keys {k : α} {l : List (α × β)} (h : k ∈ keys l) :
    ∃ v, lookup k l = some v := by
  have := lookup_isSome_iff.mpr h
  exact Option.isSome_iff_exists.mp this

theorem lookup_append_of_not_mem {k : α} {l m : List (α × β)} (h : k ∉ keys l) :
    lookup k (l ++ m) = lookup k m := by
  induction l with
  | nil => rfl
  | cons p l ih =>
    simp only [keys_cons, List.mem_cons, not_or] at h
    rw [List.cons_append, lookup_cons, ite_eq_right (fun e => h.1 e.symm), ih h.2]

theorem lookup_append_cons_ne {k k' : α} {v : β} {l m : List (α × β)} (hne : k' ≠ k) :
    lookup k' (l ++ (k, v) :: m) = lookup k' (l ++ m) := by
  induction l with
  | nil => simp [lookup_cons, Ne.symm hne]
  | cons p l ih => simp only [List.cons_append, lookup_cons, ih]

/-! ### Pointwise maps that keep the keys -/

theorem lookup_map_keep (g : α × β → β) (k : α) :
    ∀ (l : List (α × β)), lookup k (l.map (fun p => (p.1, g p))) = (lookup k l).map (fun v => g (k, v))
  | [] => rfl
  | p :: l => by
    simp only [List.map_cons, lookup_cons]
    by_cases h : p.1 = k
    · subst h; simp
    · simp only [h, ite_false]; exact lookup_map_keep g k l

end Lookup

/-! ## Sums of `Int`-valued functions over association lists -/

section Sum
variable {α : Type u} {β : Type v} [DecidableEq α]

theorem sum_map_congr {γ : Type w} {l : List γ} {f g : γ → Int} (h : ∀ x ∈ l, f x = g x) :
    (l.map f).sum = (l.map g).sum := by
  rw [List.map_congr_left h]

/-- Under `Nodup` keys, if `f` and `g` agree away from key `k` and `(k, v)` is the entry for `k`,
the sums differ by exactly `f (k, v) - g (k, v)`. -/
theorem sum_map_single (f g : α × β → Int) (k : α) (v : β) :
    ∀ (l : List (α × β)), (keys l).Nodup → lookup k l = some v → (∀ p ∈ l, p.1 ≠ k → f p = g p) →
      (l.map f).sum = (l.map g).sum + (f (k, v) - g (k, v))
  | [], _, h, _ => by simp at h
  | p :: l, hnd, hl, hfg => by
    rw [keys_cons, List.nodup_cons] at hnd
    rw [lookup_cons] at hl
    simp only [List.map_cons, List.sum_cons]
    by_cases hp : p.1 = k
    · simp only [hp, ite_true, Option.some.injEq] at hl
      have hpe : p = (k, v) := by rw [← hp, ← hl]
      have hrest : (l.map f).sum = (l.map g).sum := by
        apply sum_map_congr
        intro x hx
        exact hfg x (List.mem_cons_of_mem _ hx) (fun e => hnd.1 (hp ▸ e ▸ mem_keys_of_mem hx))
      rw [hrest, hpe]; omega
    · simp only [hp, ite_false] at hl
      have ih := sum_map_single f g k v l hnd.2 hl (fun x hx => hfg x (List.mem_cons_of_mem _ hx))
      rw [ih, hfg p (by simp) hp]; omega

/-- If key `k` is absent and `f`, `g` agree away from `k`, the sums are equal. -/
theorem sum_map_absent (f g : α × β → Int) (k : α) (l : List (α × β)) (hk : k ∉ keys l)
    (hfg : ∀ p ∈ l, p.1 ≠ k → f p = g p) : (l.map f).sum = (l.map g).sum :=
  sum_map_congr (fun x hx => hfg x hx (fun e => hk (e ▸ mem_keys_of_mem hx)))

end Sum

/-! ## Sorted insertion -/

section Insert
variable {α : Type u} {β : Type v} [LT α] [DecidableRel (· < · : α → α → Prop)]

/-- `IsInsertion l l' k v`: `l'` is `l` with the entry `(k, v)` inserted at the position where all
earlier keys are `< k` and all later keys are `> k`. -/
def IsInsertion (l l' : List (α × β)) (k : α) (v : β) : Prop :=
  ∃ a b, l = a ++ b ∧ l' = a ++ (k, v) :: b ∧ (∀ x ∈ a, x.1 < k) ∧ (∀ x ∈ b, k < x.1)

/-- Split an association list into the maximal prefix with keys `< k` and the rest. -/
def splitLt (k : α) : List (α × β) → List (α × β) × List (α × β)
  | [] => ([], [])
  | p :: l => if p.1 < k then ((p :: (splitLt k l).1), (splitLt k l).2) else ([], p :: l)

/-- Decide `IsInsertion` (see `isInsertionB_iff`). -/
def isInsertionB [DecidableEq α] [DecidableEq β] (l l' : List (α × β)) (k : α) (v : β) : Bool :=
  decide (l' = (splitLt k l).1 ++ (k, v) :: (splitLt k l).2) &&
    (splitLt k l).2.all (fun x => decide (k < x.1))

theorem splitLt_append (k : α) : ∀ (l : List (α × β)), (splitLt k l).1 ++ (splitLt k l).2 = l
  | [] => rfl
  | p :: l => by
    unfold splitLt
    split
    · simp [splitLt_append k l]
    · rfl

theorem splitLt_fst_lt (k : α) : ∀ (l : List (α × β)), ∀ x ∈ (splitLt k l).1, x.1 < k
  | [] => by simp [splitLt]
  | p :: l => by
    unfold splitLt
    split
    · intro x hx
      rcases List.mem_cons.mp hx with rfl | hx
      · assumption
      · exact splitLt_fst_lt k l x hx
    · simp

variable [StrictTotalOrder α]

theorem splitLt_of_isInsertion (k : α) :
    ∀ (a b : List (α × β)), (∀ x ∈ a, x.1 < k) → (∀ x ∈ b, k < x.1) → splitLt k (a ++ b) = (a, b)
  | [], [], _, _ => rfl
  | [], q :: b, _, hb => by
    simp only [List.nil_append, splitLt]
    rw [ite_eq_right (lt_asymm' (hb q (by simp)))]
  | p :: a, b, ha, hb => by
    simp only [List.cons_append, splitLt]
    rw [ite_eq_left (ha p (by simp)),
      splitLt_of_isInsertion k a b (fun x hx => ha x (List.mem_cons_of_mem _ hx)) hb]

theorem isInsertionB_iff [DecidableEq α] [DecidableEq β] {l l' : List (α × β)} {k : α} {v : β} :
    isInsertionB l l' k v = true ↔ IsInsertion l l' k v := by
  unfold isInsertionB IsInsertion
  simp only [Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
  constructor
  · rintro ⟨h1, h2⟩
    exact ⟨_, _, (splitLt_append k l).symm, h1, splitLt_fst_lt k l, h2⟩
  · rintro ⟨a, b, rfl, rfl, ha, hb⟩
    rw [splitLt_of_isInsertion k a b ha hb]
    exact ⟨rfl, hb⟩

theorem IsInsertion.unique {l l₁ l₂ : List (α × β)} {k : α} {v : β}
    (h₁ : IsInsertion l l₁ k v) (h₂ : IsInsertion l l₂ k v) : l₁ = l₂ := by
  rcases h₁ with ⟨a, b, rfl, rfl, ha, hb⟩
  rcases h₂ with ⟨a', b', he, rfl, ha', hb'⟩
  have e1 := splitLt_of_isInsertion k a b ha hb
  have e2 := splitLt_of_isInsertion k a' b' ha' hb'
  rw [he, e2] at e1
  simp only [Prod.mk.injEq] at e1
  rw [e1.1, e1.2]

/-- In a strictly sorted list without key `k`, `splitLt` yields a valid insertion point. -/
theorem isInsertion_splitLt (k : α) (v : β) :
    ∀ (l : List (α × β)), (keys l).Pairwise (· < ·) → k ∉ keys l →
      IsInsertion l ((splitLt k l).1 ++ (k, v) :: (splitLt k l).2) k v := by
  intro l hs hk
  refine ⟨_, _, (splitLt_append k l).symm, rfl, splitLt_fst_lt k l, ?_⟩
  induction l with
  | nil => simp [splitLt]
  | cons p l ih =>
    simp only [keys_cons, List.pairwise_cons, List.mem_cons, not_or] at hs hk
    unfold splitLt
    split
    · exact ih hs.2 hk.2
    · rename_i hp
      have hkp : k < p.1 := lt_of_not_lt_of_ne hp (fun e => hk.1 e.symm)
      intro x hx
      rcases List.mem_cons.mp hx with rfl | hx
      · exact hkp
      · exact StrictTotalOrder.trans hkp (hs.1 x.1 (mem_keys_of_mem hx))

theorem IsInsertion.mem {l l' : List (α × β)} {k : α} {v : β} (h : IsInsertion l l' k v)
    {x : α × β} : x ∈ l' ↔ x = (k, v) ∨ x ∈ l := by
  rcases h with ⟨a, b, rfl, rfl, _, _⟩
  simp only [List.mem_append, List.mem_cons]
  constructor
  · rintro (h | h | h) <;> simp [h]
  · rintro (h | h | h) <;> simp [h]

theorem IsInsertion.sorted {l l' : List (α × β)} {k : α} {v : β} (h : IsInsertion l l' k v)
    (hs : (keys l).Pairwise (· < ·)) : (keys l').Pairwise (· < ·) := by
  rcases h with ⟨a, b, rfl, rfl, ha, hb⟩
  simp only [keys_append, keys_cons, List.pairwise_append, List.pairwise_cons, List.mem_cons] at hs ⊢
  refine ⟨hs.1, ⟨fun y hy => ?_, hs.2.1⟩, fun x hx y hy => ?_⟩
  · rcases mem_keys_iff.mp hy with ⟨w, hw⟩
    exact hb (y, w) hw
  · rcases mem_keys_iff.mp hx with ⟨w, hw⟩
    have hxk : x < k := ha (x, w) hw
    rcases hy with rfl | hy
    · exact hxk
    · rcases mem_keys_iff.mp hy with ⟨w', hw'⟩
      exact StrictTotalOrder.trans hxk (hb (y, w') hw')

theorem IsInsertion.lookup_self [DecidableEq α] {l l' : List (α × β)} {k : α} {v : β}
    (h : IsInsertion l l' k v) : lookup k l' = some v := by
  rcases h with ⟨a, b, rfl, rfl, ha, _⟩
  have : k ∉ keys a := fun hk => by
    rcases mem_keys_iff.mp hk with ⟨w, hw⟩
    exact StrictTotalOrder.irrefl k (ha (k, w) hw)
  rw [lookup_append_of_not_mem this, lookup_cons, ite_eq_left (rfl : k = k)]

theorem IsInsertion.lookup_ne [DecidableEq α] {l l' : List (α × β)} {k k' : α} {v : β}
    (h : IsInsertion l l' k v) (hne : k' ≠ k) : lookup k' l' = lookup k' l := by
  rcases h with ⟨a, b, rfl, rfl, _, _⟩
  exact lookup_append_cons_ne hne

theorem IsInsertion.sum {l l' : List (α × β)} {k : α} {v : β} (h : IsInsertion l l' k v)
    (f : α × β → Int) : (l'.map f).sum = (l.map f).sum + f (k, v) := by
  rcases h with ⟨a, b, rfl, rfl, _, _⟩
  simp only [List.map_append, List.map_cons, List.sum_append, List.sum_cons]
  omega

end Insert

end Guardrail
