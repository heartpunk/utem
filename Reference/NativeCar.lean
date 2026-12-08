module

public import Ayxg.Storage.CborArtifact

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
def decode (artifact : Artifact) : Decode Shard := do
  let payload ← fieldValue artifact.payload
  unless (← (← field payload "schema").getStr?) == "wruh-fresh-shard-v1" do
    throw "expected a native WRUH shard payload"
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

namespace Futamura.Reference.NativeCar

open Ayxg.Storage
open Car (Value)
open NativeShard (Shard)

abbrev Key := List UInt8

structure ShardRef where
  start : Nat
  stop : Nat
  sites : Nat
  edges : Nat
  unmodeled : Nat
  bytes : Nat
  image : String
  payload : Key

private def field (v : Value) (name : String) : Except String Value := do
  let .map xs := v | throw "expected a native WRUH control map"
  let some (_, val) := xs.find? (fun x => x.1 == name) | throw s!"missing {name}"
  return val

private def text (v : Value) : Except String String :=
  match v with
  | .text s => pure s
  | _ => throw "expected text"

private def nat (v : Value) : Except String Nat :=
  match v with
  | .int (.ofNat n) => pure n
  | _ => throw "expected a nonnegative integer"

private def link (v : Value) : Except String Key :=
  match v with
  | .link a => pure a.data.toList
  | _ => throw "expected an IPLD link"

private def array (v : Value) : Except String (Array Value) :=
  match v with
  | .array a => pure a
  | _ => throw "expected an array"

private def shardRef (v : Value) : Except String ShardRef := do
  unless (← text (← field v "schema")) == "wruh-fresh-shard-dag-cbor-v1" &&
      (← text (← field v "payload_codec")) == "ayxg-cbor-v1" do
    throw "expected a native DAG-CBOR WRUH shard, not JSON or UnixFS"
  let start ← nat (← field v "start")
  let stop ← nat (← field v "end")
  let sites ← nat (← field v "sites")
  let edges ← nat (← field v "edges")
  let unmodeled ← nat (← field v "unmodeled")
  unless start < stop && unmodeled ≤ sites && sites - unmodeled ≤ edges do
    throw "invalid WRUH shard bounds or counts"
  return ⟨start, stop, sites, edges, unmodeled,
    ← nat (← field v "payload_bytes"), ← text (← field v "image_sha256"),
    ← link (← field v "payload")⟩

private structure Index where
  root : Option Key := none
  image : Option String := none
  refs : Array Key := #[]
  controls : Std.HashMap Key ShardRef := {}

private def key (cid : ByteArray) : Key := cid.data.toList

private inductive Root where
  | bundle (image : String) (refs : Array Key)
  | shard (ref : ShardRef)

private def parseRoot (v : Value) : Except String Root := do
  match (← text (← field v "schema")) with
  | "wruh-fresh-bundle-dag-cbor-v1" =>
    let refs ← (← array (← field v "shards")).mapM link
    unless !refs.isEmpty && refs.toList.eraseDups.length == refs.size do
      throw "empty native bundle or repeated shard references"
    return .bundle (← text (← field v "image_sha256")) refs
  | "wruh-fresh-shard-dag-cbor-v1" => return .shard (← shardRef v)
  | _ => throw "expected a native WRUH bundle or shard root"

private def index (path : System.FilePath) : IO (Array ShardRef) := do
  let s ← Car.foldFile path.toString ({} : Index)
    (fun s r => do
      if s.root.isSome then throw (IO.userError "WRUH CAR must have exactly one root")
      pure { s with root := some (key r) })
    (fun s cid data => do
      let k := key cid
      if s.image.isNone then
        unless s.root == some k do throw (IO.userError "expected a root-first WRUH CAR")
        match ← IO.ofExcept (parseRoot (← Car.decodeDagCbor data)) with
        | .bundle image refs => pure { s with image := some image, refs }
        | .shard ref =>
          pure { s with image := some ref.image, refs := #[k], controls := s.controls.insert k ref }
      else if s.refs.contains k then
        if s.controls.contains k then throw (IO.userError "repeated WRUH shard control")
        let ref ← IO.ofExcept (shardRef (← Car.decodeDagCbor data))
        unless s.image == some ref.image do
          throw (IO.userError "bundle and shard images differ")
        pure { s with controls := s.controls.insert k ref }
      else pure s)
  unless s.image.isSome do throw (IO.userError "missing native WRUH root block")
  let mut stop := 0
  let mut payloads : Std.HashSet Key := {}
  let mut refs := #[]
  for cid in s.refs do
    let some ref := s.controls[cid]? | throw (IO.userError "missing WRUH shard control")
    unless stop ≤ ref.start && !payloads.contains ref.payload do
      throw (IO.userError "overlapping, unsorted, or repeated WRUH shards")
    stop := ref.stop
    payloads := payloads.insert ref.payload
    refs := refs.push ref
  return refs

/-- Fold the selected native WRUH shards through AYXG's Lean CAR and expression
    decoders. Selection is by the producer's half-open object-offset range.
    The callback gets one shard at a time, in CAR order. Its expression
    indices are local to its native payload, not renumbered across shards.

    The two streaming passes support both control-before-payload and
    payload-before-control layout. We do not hold the full CAR in memory.
    A selected payload must exist, have the advertised byte count, and
    agree with its control block before the callback can use it. -/
def foldSelected (path : System.FilePath) (select : ShardRef → Bool)
    (initial : α) (visit : α → ShardRef → Shard → IO α) :
    IO α := do
  let refs := (← index path).filter select
  if refs.isEmpty then throw (IO.userError "no WRUH shards matched the selection")
  let chosen := refs.foldl (fun (m : Std.HashMap Key ShardRef) r => m.insert r.payload r) {}
  let (a, pending) ← Car.foldFile path.toString (initial, chosen)
    (fun s _ => pure s)
    (fun (a, pending) cid data => do
      let k := key cid
      let some ref := pending[k]? | return (a, pending)
      unless data.size == ref.bytes do throw (IO.userError "WRUH payload size mismatch")
      let artifact ← IO.ofExcept (CborArtifact.unpack (← Car.decodeDagCbor data))
      let shard ← IO.ofExcept (NativeShard.decode artifact)
      unless shard.image == ref.image && shard.edges.size == ref.edges &&
          shard.unmodeled.size == ref.unmodeled && shard.occurrences.size == ref.sites do
        throw (IO.userError "native WRUH payload disagrees with its control")
      return (← visit a ref shard, pending.erase k))
  unless pending.isEmpty do throw (IO.userError "missing selected WRUH payload")
  return a

end Futamura.Reference.NativeCar
