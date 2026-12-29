import Reference.NativeCar

open Ayxg.Storage Futamura.Reference

private def image : NativeCar.LoadedObject :=
  ⟨String.ofList (List.replicate 64 'a'), String.ofList (List.replicate 64 'b')⟩

private def read (path : System.FilePath) (root : ByteArray) (expected : NativeCar.LoadedObject) :
    IO Nat :=
  NativeCar.foldLoaded expected path (fun _ => true) 0
    (fun n _ shard => pure (n + shard.unmodeled.size)) (some root.data.toList)

private def rejects (action : IO Nat) (message : String) : IO Unit := do
  try
    discard action
  catch e =>
    if e.toString.contains message then return
    throw e
  throw (IO.userError s!"expected rejection: {message}")

def main : IO Unit := do
  let some tmp ← IO.getEnv "TEST_TMPDIR" | throw (IO.userError "run via Bazel test")
  let path := System.FilePath.mk tmp / "synthetic.car"
  let extraction : Car.Value := .map #[
    ("schema", .text "wruh-fresh-instructions-v2"), ("declarations", .array #[]),
    ("occurrences", .array #[.int 0]), ("local_edges", .array #[]), ("unmodeled", .array #[.int 0])]
  let artifact ← IO.ofExcept (CborArtifact.Artifact.ofRoots (Γ := []) [] (.map #[
    ("schema", .text "wruh-fresh-shard-v2"), ("image_sha256", .text image.imageDigest),
    ("load_sha256", .text image.loadDigest), ("extraction", extraction)]))
  let payload ← artifact.encode
  let link ← Car.dagCborCid payload
  let control ← Car.encodeDagCbor (.map #[
    ("schema", .text "wruh-fresh-shard-dag-cbor-v2"), ("image_sha256", .text image.imageDigest),
    ("load_sha256", .text image.loadDigest), ("payload_codec", .text "ayxg-cbor-v1"),
    ("start", .int 0), ("end", .int 4), ("sites", .int 1), ("edges", .int 0),
    ("unmodeled", .int 1), ("payload_bytes", .int (.ofNat payload.size)), ("payload", .link link)])
  let root ← Car.dagCborCid control
  Car.writeFile path #[root] fun emit => do
    emit root control
    emit link payload
  unless (← read path root image) == 1 do throw (IO.userError "lost unmodeled site")
  rejects (read path link image) "WRUH root CID mismatch"
  rejects (read path root { image with loadDigest := image.imageDigest }) "WRUH object or load identity mismatch"
