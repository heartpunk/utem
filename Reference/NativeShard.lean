module

public import Ayxg.Storage.CborArtifact
public import Ayxg.LTS.QfAbv.SymbolicTransition

public section

/-!
Decode native WRUH instruction records with AYXG's canonical Lean decoder.
Root indices are local to the shard. Sparse updates remain sparse, and
unmodeled sites and external effects are kept rather than filtered out.
-/

namespace Futamura.Reference.NativeShard

open Lean Ayxg.QfAbv
open Ayxg.Storage.CborArtifact (Artifact fieldValue)
open Ayxg.QfAbv.JsonCodec (field asSort lookup parseDecl)

abbrev Decode := Except String

structure Edge (Γ : Ctx) where
  site : Nat
  outcome : Nat
  source : Nat
  nativeGuard : Expr Γ .bool
  update : List (String × TypedExpr Γ)
  mirroredPC : Expr Γ (.bv 64)
  target : Json
  original : Json

structure Shard where
  image : String
  context : Ctx
  roots : Array (TypedExpr context)
  occurrences : Array Json
  edges : Array (Edge context)
  unmodeled : Array Json

private def root (roots : Array (TypedExpr Γ)) (j : Json) : Decode (TypedExpr Γ) := do
  let fields ← j.getObj?
  unless fields.toList.length == 1 do throw "expected a single expression reference"
  let i ← (← field j "$expr").getNat?
  let some term := roots[i]? | throw s!"expression reference {i} is outside its shard"
  pure term

private def edge (Γ : Ctx) (roots : Array (TypedExpr Γ)) (raw : Json) :
    Decode (Edge Γ) := do
  let id ← field raw "edge_id"
  let summary ← field raw "summary"
  let assignments ← (← field summary "simultaneous_update").getArr?
  let assignments ← assignments.toList.mapM fun a => do
    let name ← (← field a "name").getStr?
    let val ← root roots (← field a "value")
    let expected ← lookup name Γ
    let _ ← asSort expected.sort val
    pure (name, val)
  let names := assignments.map Prod.fst
  unless names.eraseDups.length == names.length do throw "repeated WRUH assignment"
  let target ← field summary "target"
  let kind ← (← field target "kind").getStr?
  match kind with
  | "symbolic" => let _ ← asSort (.bv 64) (← root roots (← field target "value")); pure ()
  | "address" =>
    let address ← (← field target "value").getNat?
    unless address < 2^64 do throw "WRUH target address exceeds 64 bits"
  | "halt" | "error" | "stuck" => pure ()
  | _ => throw s!"unknown WRUH target kind {kind}"
  let source ← (← field raw "source").getNat?
  unless source < 2^64 do throw "WRUH source address exceeds 64 bits"
  return {
    site := ← (← field id "static_occurrence_id").getNat?
    outcome := ← (← field id "outcome_id").getNat?
    source
    nativeGuard := ← asSort .bool (← root roots (← field summary "guard"))
    update := assignments
    mirroredPC := ← asSort (.bv 64) (← root roots (← field summary "mirrored_pc"))
    target
    original := raw
  }

/-- Load a native WRUH payload block after the source-owned CAR reader has
    authenticated it and followed the bundle's shard link. -/
def decode (artifact : Artifact) (expectedLoad : Option String := none) : Decode Shard := do
  let payload ← fieldValue artifact.payload
  let schema ← (← field payload "schema").getStr?
  match expectedLoad with
  | none =>
    unless schema == "wruh-fresh-shard-v1" && (field payload "load_sha256").toOption.isNone do
      throw "legacy reader requires an unbound WRUH v1 payload"
  | some digest =>
    unless schema == "wruh-fresh-shard-v2" && (← (← field payload "load_sha256").getStr?) == digest do
      throw "WRUH payload load identity mismatch"
  let image ← (← field payload "image_sha256").getStr?
  let extraction ← field payload "extraction"
  unless (← (← field extraction "schema").getStr?) == "wruh-fresh-instructions-v2" do
    throw "unsupported WRUH extraction schema"
  let Γ ← (← (← field extraction "declarations").getArr?).toList.mapM parseDecl
  let names := Γ.map (·.name)
  unless names.eraseDups.length == names.length do throw "ambiguous declaration context"
  let roots := (← artifact.readRoots Γ).toArray
  let edges ← (← (← field extraction "local_edges").getArr?).mapM (edge Γ roots)
  let unmodeled ← match field extraction "unmodeled" with
    | .ok raw => raw.getArr?
    | .error _ => pure #[]
  let occurrences ← (← field extraction "occurrences").getArr?
  return ⟨image, Γ, roots, occurrences, edges, unmodeled⟩

end Futamura.Reference.NativeShard
