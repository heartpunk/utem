module

public import Reference.Transfer
public import FirstFutamura

@[expose] public section

namespace Futamura.Reference
open Ayxg.QfAbv Ayxg.LTS.QfAbv

abbrev Index (budget : Nat) := Fin (budget + 2)
def fallbackIndex (budget : Nat) : Index budget := ⟨0, by omega⟩
def entryIndex (budget : Nat) : Index budget := ⟨1, by omega⟩

/-- Slots zero and one are reserved for fallback and the specialized entry.
The remaining slots bound context discovery, independently of code or dynamic input. -/
structure ContextTable (Γ : Ctx) (budget : Nat) where
  get : Index budget → Facts Γ
  fallback : get (fallbackIndex budget) = []
  discovered : Nat
  discovered_le : discovered ≤ budget

def ContextTable.Active (table : ContextTable Γ budget) (i : Index budget) : Prop :=
  i.val < table.discovered + 2

/-- Fallback, entry, and the discovered contexts, in tag order. -/
def ContextTable.activeIndices (table : ContextTable Γ budget) : List (Index budget) :=
  (List.finRange (table.discovered + 2)).map
    (Fin.castLE (Nat.add_le_add_right table.discovered_le 2))

theorem ContextTable.mem_activeIndices (table : ContextTable Γ budget) (i : Index budget) :
    i ∈ table.activeIndices ↔ table.Active i := by
  constructor
  · intro h
    obtain ⟨j, _, rfl⟩ := List.mem_map.mp h
    exact j.isLt
  · intro h
    exact List.mem_map.mpr ⟨⟨i.val, h⟩, by simp, Fin.ext rfl⟩

theorem ContextTable.active_fallback (table : ContextTable Γ budget) :
    table.Active (fallbackIndex budget) := by simp [ContextTable.Active, fallbackIndex]

theorem ContextTable.active_entry (table : ContextTable Γ budget) :
    table.Active (entryIndex budget) := by simp [ContextTable.Active, entryIndex]

variable [FPInterpretation]

/-- A deliberately simple bounded worklist: each round adds one unseen context.
Final graph emission decides all targets from the completed immutable table.
Missing successors enter the empty-facts context with their full state intact. -/
def discover (cells : Tracked Γ) (source : Sketch.System Γ E) (initial : Facts Γ) :
    Nat → List (Facts Γ) → List (Facts Γ)
  | 0, extra => extra
  | fuel + 1, extra =>
    let known := [] :: initial :: extra
    -- Discover from the entry and its successors, never from the generic fallback.
    -- Discard guards already known false so they do not consume the context budget.
    let candidates := (initial :: extra).flatMap fun facts =>
      (source.transAt ()).filterMap fun edge =>
        let label := source.edgeSemantics.symbolicLabel edge
        if literal? (specialize facts label.guard).val = some (.bool false) then none
        else some (advance cells facts label.update)
    match candidates.find? (fun facts => decide (facts ∉ known)) with
    | none => extra
    | some next => discover cells source initial fuel (extra ++ [next])

def buildContexts (budget : Nat) (cells : Tracked Γ) (source : Sketch.System Γ E)
    (entry : StateUpdate Γinput Γ) : ContextTable Γ budget :=
  let initial := seed entry cells
  let extra := discover cells source initial budget []
  { get := fun i =>
      if i.val = 0 then [] else if i.val = 1 then initial else
        (extra[i.val - 2]?).getD []
    fallback := by simp [fallbackIndex]
    discovered := min extra.length budget
    discovered_le := Nat.min_le_right _ _ }

theorem buildContexts_entry (budget : Nat) (cells : Tracked Γ)
    (source : Sketch.System Γ E) (entry : StateUpdate Γinput Γ) :
    (buildContexts budget cells source entry).get (entryIndex budget) = seed entry cells := by
  simp [buildContexts, entryIndex]

/-- Search returns its equality proof; no table correctness assumption is postulated. -/
def findContext (table : ContextTable Γ budget) (wanted : Facts Γ) :
    (indices : List (Index budget)) →
      Option { i : Index budget // i ∈ indices ∧ table.get i = wanted }
  | [] => none
  | i :: rest =>
    if h : table.get i = wanted then some ⟨i, List.mem_cons_self, h⟩ else
      (findContext table wanted rest).map fun hit =>
        ⟨hit.val, List.mem_cons_of_mem _ hit.property.1, hit.property.2⟩

def chooseTarget (table : ContextTable Γ budget) (wanted : Facts Γ) :
    { i : Index budget // table.Active i ∧ (table.get i = wanted ∨ table.get i = []) } :=
  match findContext table wanted table.activeIndices with
  | some found => ⟨found.val, (table.mem_activeIndices _).mp found.property.1,
      Or.inl found.property.2⟩
  | none => ⟨fallbackIndex budget, table.active_fallback, Or.inr table.fallback⟩

theorem chooseTarget_consistent (table : ContextTable Γ budget) (wanted : Facts Γ)
    (ρ : Env Γ) (h : Holds wanted ρ) : Holds (table.get (chooseTarget table wanted).val) ρ := by
  rcases (chooseTarget table wanted).property.2 with exact | empty
  · rw [exact]; exact h
  · rw [empty]; exact holds_nil ρ

end Futamura.Reference
