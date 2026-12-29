module

public import Reference.NativeShard

public section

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

/-- The consumer pins both the selected object and its runtime layout.
    The same library bytes can occur in distinct load environments. -/
structure LoadedObject where
  imageDigest : String
  loadDigest : String

private def checkIdentity (expected : Option LoadedObject) (value : Value)
    (kind : String) : Except String Unit := do
  let schema ← text (← field value "schema")
  match expected with
  | none =>
    unless schema == kind ++ "-v1" && (field value "load_sha256").toOption.isNone do
      throw "legacy reader cannot relocate a load-bound WRUH CAR. Use foldLoaded with the expected object and load digests."
  | some identity =>
    unless schema == kind ++ "-v2" do throw "expected a load-bound WRUH v2 CAR"
    unless (← text (← field value "image_sha256")) == identity.imageDigest &&
        (← text (← field value "load_sha256")) == identity.loadDigest do
      throw "WRUH object or load identity mismatch"

private def shardRef (expected : Option LoadedObject) (v : Value) : Except String ShardRef := do
  checkIdentity expected v "wruh-fresh-shard-dag-cbor"
  unless (← text (← field v "payload_codec")) == "ayxg-cbor-v1" do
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
  wanted : Std.HashSet Key := {}
  controls : Std.HashMap Key ShardRef := {}

private def key (cid : ByteArray) : Key := cid.data.toList

private inductive Root where
  | bundle (image : String) (refs : Array Key)
  | shard (ref : ShardRef)

private def parseRoot (expected : Option LoadedObject) (v : Value) : Except String Root := do
  match (← text (← field v "schema")) with
  | "wruh-fresh-bundle-dag-cbor-v1" | "wruh-fresh-bundle-dag-cbor-v2" =>
    checkIdentity expected v "wruh-fresh-bundle-dag-cbor"
    let refs ← (← array (← field v "shards")).mapM link
    unless !refs.isEmpty && (Std.HashSet.ofArray refs).size == refs.size do
      throw "empty native bundle or repeated shard references"
    return .bundle (← text (← field v "image_sha256")) refs
  | "wruh-fresh-shard-dag-cbor-v1" | "wruh-fresh-shard-dag-cbor-v2" =>
    return .shard (← shardRef expected v)
  | _ => throw "expected a native WRUH bundle or shard root"

private def index (pinned : Option Key) (expected : Option LoadedObject) (path : System.FilePath) : IO (Array ShardRef) := do
  let s ← Car.foldFile path.toString ({} : Index)
    (fun s r => do
      if s.root.isSome then throw (IO.userError "WRUH CAR must have exactly one root")
      if let some wanted := pinned then
        unless key r == wanted do throw (IO.userError "WRUH root CID mismatch")
      pure { s with root := some (key r) })
    (fun s cid data => do
      let k := key cid
      if s.image.isNone then
        unless s.root == some k do throw (IO.userError "expected a root-first WRUH CAR")
        match ← IO.ofExcept (parseRoot expected (← Car.decodeDagCbor data)) with
        | .bundle image refs => pure { s with image := some image, refs, wanted := Std.HashSet.ofArray refs }
        | .shard ref =>
          pure { s with image := some ref.image, refs := #[k], controls := s.controls.insert k ref }
      else if s.wanted.contains k then
        if s.controls.contains k then throw (IO.userError "repeated WRUH shard control")
        let ref ← IO.ofExcept (shardRef expected (← Car.decodeDagCbor data))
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

private def decodePayload (expected : Option LoadedObject) (ref : ShardRef) (data : ByteArray) : IO Shard := do
  unless data.size == ref.bytes do throw (IO.userError "WRUH payload size mismatch")
  let artifact ← IO.ofExcept (CborArtifact.unpack (← Car.decodeDagCbor data))
  let shard ← IO.ofExcept (NativeShard.decode artifact (expected.map LoadedObject.loadDigest))
  unless shard.image == ref.image && shard.edges.size == ref.edges &&
      shard.unmodeled.size == ref.unmodeled && shard.occurrences.size == ref.sites do
    throw (IO.userError "native WRUH payload disagrees with its control")
  return shard

/-- Fold the selected native WRUH shards through AYXG's Lean CAR and expression
    decoders. Selection is by the producer's half-open object-offset range.
    The callback gets one shard at a time, in CAR order. Its expression
    indices are local to its native payload, not renumbered across shards.

    The two streaming passes support both control-before-payload and
    payload-before-control layout. We do not hold the full CAR in memory.
    A selected payload must exist, have the advertised byte count, and
    agree with its control block before the callback can use it. -/
private def foldChecked (pinned : Option Key) (expected : Option LoadedObject) (path : System.FilePath) (select : ShardRef → Bool)
    (initial : α) (visit : α → ShardRef → Shard → IO α) :
    IO α := do
  let refs := (← index pinned expected path).filter select
  if refs.isEmpty then throw (IO.userError "no WRUH shards matched the selection")
  let chosen := refs.foldl (fun (m : Std.HashMap Key ShardRef) r => m.insert r.payload r) {}
  let (a, pending) ← Car.foldFile path.toString (initial, chosen)
    (fun s r => do
      if let some wanted := pinned then
        unless key r == wanted do throw (IO.userError "WRUH root changed between passes")
      pure s)
    (fun (a, pending) cid data => do
      let k := key cid
      let some ref := pending[k]? | return (a, pending)
      let shard ← decodePayload expected ref data
      return (← visit a ref shard, pending.erase k))
  unless pending.isEmpty do throw (IO.userError "missing selected WRUH payload")
  return a

def foldLoaded (expected : LoadedObject) (path : System.FilePath) (select : ShardRef → Bool)
    (initial : α) (visit : α → ShardRef → Shard → IO α)
    (pinned : Option Key := none) : IO α := do
  let digest := fun (value : String) => value.length == 64 &&
    value.toList.all (fun character => character.isDigit || ('a' ≤ character && character ≤ 'f'))
  unless digest expected.imageDigest && digest expected.loadDigest do
    throw (IO.userError "expected lowercase SHA256 digests")
  foldChecked pinned (some expected) path select initial visit

end Futamura.Reference.NativeCar
