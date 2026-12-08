"""Selective CARv1 ingestion for AYXG's native indexed DAG-CBOR artifacts.

AYXG owns the payload codec. `decode_document` validates `ayxg-cbor-v1` and
returns its indexed document without hydrating, pruning, or renumbering the
expression DAG. This module only indexes CARv1 blocks and selects WRUH shard
controls; it does not implement an AYXG payload codec.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any, BinaryIO

import dag_cbor
from ayxg.cbor_codec import decode_document

DAG_CBOR = 0x71
MAX_CONTROL_BYTES = 1 << 20
MAX_SELECTED_BYTES = 64 << 20
MAX_SELECTED_SHARDS = 8


class NativeCarError(ValueError):
    """Malformed CAR framing, CID, WRUH control, or AYXG native document."""


@dataclass(frozen=True)
class BlockRef:
    cid: bytes
    codec: int
    offset: int
    size: int


@dataclass(frozen=True)
class NativeDocument:
    cid_hex: str
    document: dict[str, Any]


@dataclass(frozen=True)
class ShardRegion:
    start: int
    end: int
    sites: int
    edges: int
    unmodeled: int
    sites_sha256: str


@dataclass(frozen=True)
class NativeShard:
    region: ShardRegion
    cid_hex: str
    document: dict[str, Any]


@dataclass(frozen=True)
class BundleSlice:
    image_sha256: str
    metadata_cid_hex: str
    shards: tuple[NativeShard, ...]


def _read_uvarint(stream: BinaryIO, *, eof_ok: bool = False) -> int | None:
    result = shift = 0
    while True:
        byte = stream.read(1)
        if not byte:
            if eof_ok and shift == 0:
                return None
            raise NativeCarError("truncated CAR varint")
        b = byte[0]
        result |= (b & 0x7f) << shift
        if not b & 0x80:
            return result
        shift += 7
        if shift > 63:
            raise NativeCarError("CAR varint exceeds 64 bits")


def _cid_from_stream(stream: BinaryIO) -> tuple[bytes, int]:
    raw = bytearray()

    def read_varint() -> int:
        value = shift = 0
        while True:
            b = stream.read(1)
            if not b:
                raise NativeCarError("truncated CID")
            raw.extend(b)
            byte = b[0]
            value |= (byte & 0x7f) << shift
            if not byte & 0x80:
                return value
            shift += 7
            if shift > 63:
                raise NativeCarError("CID varint exceeds 64 bits")

    version = read_varint()
    codec = read_varint()
    hash_code = read_varint()
    digest_size = read_varint()
    if version != 1 or hash_code != 0x12 or digest_size != 32:
        raise NativeCarError("expected CIDv1 with a SHA-256 multihash")
    digest = stream.read(digest_size)
    if len(digest) != digest_size:
        raise NativeCarError("truncated CID digest")
    raw.extend(digest)
    if codec != DAG_CBOR:
        raise NativeCarError("native CAR blocks must use the DAG-CBOR codec")
    return bytes(raw), codec


def _link_bytes(value: Any, field: str) -> bytes:
    try:
        cid = bytes(value)
    except (TypeError, ValueError) as exc:
        raise NativeCarError(f"{field} is not a DAG-CBOR CID link") from exc
    if len(cid) != 36 or cid[:4] != b"\x01\x71\x12\x20":
        raise NativeCarError(f"{field} is not a CIDv1 DAG-CBOR SHA-256 link")
    return cid


def _verify(cid: bytes, payload: bytes) -> None:
    if hashlib.sha256(payload).digest() != cid[4:]:
        raise NativeCarError(f"CID digest mismatch: {cid.hex()}")


class _CarIndex:
    """Offset-only CAR index; bulk block bytes are read only when selected."""

    def __init__(self, path: str | Path):
        self.path = Path(path)
        self.blocks: dict[bytes, BlockRef] = {}
        self.root_cids: tuple[bytes, ...] = ()
        self._index()

    def _index(self) -> None:
        size = self.path.stat().st_size
        with self.path.open("rb") as stream:
            header_size = _read_uvarint(stream)
            if header_size is None or not 0 < header_size <= MAX_CONTROL_BYTES:
                raise NativeCarError("invalid CARv1 header size")
            header_bytes = stream.read(header_size)
            if len(header_bytes) != header_size:
                raise NativeCarError("truncated CARv1 header")
            try:
                header = dag_cbor.decode(header_bytes)
            except Exception as exc:
                raise NativeCarError(f"invalid DAG-CBOR CARv1 header: {exc}") from exc
            if not isinstance(header, dict) or header.get("version") != 1:
                raise NativeCarError("expected CARv1 header")
            roots = header.get("roots")
            if not isinstance(roots, list) or not roots:
                raise NativeCarError("CARv1 header has no roots")
            self.root_cids = tuple(_link_bytes(root, "CAR root") for root in roots)

            while True:
                section_size = _read_uvarint(stream, eof_ok=True)
                if section_size is None:
                    break
                if section_size < 36:
                    raise NativeCarError("CAR section is shorter than its CID")
                cid, codec = _cid_from_stream(stream)
                payload_size = section_size - len(cid)
                offset = stream.tell()
                if offset + payload_size > size:
                    raise NativeCarError("CAR section extends beyond EOF")
                current = BlockRef(cid, codec, offset, payload_size)
                previous = self.blocks.get(cid)
                if previous is not None and previous.size != current.size:
                    raise NativeCarError("duplicate CID has inconsistent block sizes")
                self.blocks.setdefault(cid, current)
                stream.seek(payload_size, 1)
            if not self.blocks:
                raise NativeCarError("CAR has no blocks")
            if any(cid not in self.blocks for cid in self.root_cids):
                raise NativeCarError("CAR root block is missing")

    def read_block(self, cid: bytes, *, max_bytes: int | None = None) -> bytes:
        block = self.blocks.get(cid)
        if block is None:
            raise NativeCarError(f"missing linked block {cid.hex()}")
        if max_bytes is not None and block.size > max_bytes:
            raise NativeCarError(f"selected block exceeds {max_bytes} byte limit")
        with self.path.open("rb") as stream:
            stream.seek(block.offset)
            payload = stream.read(block.size)
        if len(payload) != block.size:
            raise NativeCarError("selected CAR block is truncated")
        _verify(cid, payload)
        return payload

    def read_control(self, cid: bytes) -> dict[str, Any]:
        payload = self.read_block(cid, max_bytes=MAX_CONTROL_BYTES)
        try:
            value = dag_cbor.decode(payload)
        except Exception as exc:
            raise NativeCarError(f"invalid DAG-CBOR control block: {exc}") from exc
        if not isinstance(value, dict):
            raise NativeCarError("WRUH control block must be a DAG-CBOR map")
        return value

    def read_ayxg(self, cid: bytes, expected_bytes: int | None = None) -> NativeDocument:
        payload = self.read_block(cid, max_bytes=MAX_SELECTED_BYTES)
        if expected_bytes is not None and len(payload) != expected_bytes:
            raise NativeCarError("native AYXG payload length differs from shard control")
        try:
            document = decode_document(payload)
        except Exception as exc:
            raise NativeCarError(f"AYXG rejected native DAG-CBOR document: {exc}") from exc
        if (not isinstance(document, dict) or document.get("schema") != "ayxg-artifact-dag-v1"
                or document.get("expression_dag", {}).get("encoding") != "typed-expr-roots-dag-v1"):
            raise NativeCarError("AYXG decoder returned an unexpected indexed document")
        return NativeDocument(cid.hex(), document)


def read_native_document(path: str | Path) -> NativeDocument:
    """Read a CARv1 whose root is one native `ayxg-cbor-v1` block."""
    car = _CarIndex(path)
    if len(car.root_cids) != 1:
        raise NativeCarError("a native AYXG CAR must have exactly one root")
    return car.read_ayxg(car.root_cids[0])


def _validate_shard(document: dict[str, Any], control: dict[str, Any], image: str) -> ShardRegion:
    if control.get("image_sha256") != image:
        raise NativeCarError("shard and bundle image digests differ")
    if control.get("payload_codec") != "ayxg-cbor-v1":
        raise NativeCarError("shard payload is not the native AYXG codec")
    payload = document.get("payload")
    if not isinstance(payload, dict) or payload.get("image_sha256") != image:
        raise NativeCarError("AYXG payload image digest differs from bundle")
    extraction = payload.get("extraction")
    if not isinstance(extraction, dict):
        raise NativeCarError("AYXG payload has no extraction record")
    sites = extraction.get("occurrences")
    edges = extraction.get("local_edges")
    gaps = extraction.get("unmodeled", [])
    if not all(isinstance(records, list) for records in (sites, edges, gaps)):
        raise NativeCarError("invalid site, edge, or unmodeled records")
    start, end = control.get("start"), control.get("end")
    if type(start) is not int or type(end) is not int or not 0 <= start < end:
        raise NativeCarError("invalid shard region")
    counts = (len(sites), len(edges), len(gaps))
    expected = tuple(control.get(k) for k in ("sites", "edges", "unmodeled"))
    if counts != expected:
        raise NativeCarError("shard counts disagree with native payload")
    previous = -1
    site_ids = []
    sites_by_id = {}
    for site in sites:
        if not isinstance(site, dict) or type(site.get("static_occurrence_id")) is not int:
            raise NativeCarError("invalid native site identity")
        site_id = site["static_occurrence_id"]
        origin = site.get("origin")
        offset = origin.get("object_offset") if isinstance(origin, dict) else None
        if not previous < site_id < (1 << 64) or type(offset) is not int or not start <= offset < end:
            raise NativeCarError("site identity/order or region is invalid")
        previous = site_id
        site_ids.append(site_id)
        sites_by_id[site_id] = site
    digest = hashlib.sha256(b"".join(site.to_bytes(8, "big") for site in site_ids)).hexdigest()
    if digest != control.get("sites_sha256"):
        raise NativeCarError("ordered site digest differs from shard control")
    gap_ids = set()
    for gap in gaps:
        site_id = gap.get("static_occurrence_id") if isinstance(gap, dict) else None
        if type(site_id) is not int or site_id not in sites_by_id or site_id in gap_ids:
            raise NativeCarError("unmodeled site identity is invalid")
        gap_ids.add(site_id)
    edge_ids = set()
    outcomes_by_site: dict[int, int] = {}
    previous_edge = (-1, -1)
    for edge in edges:
        ident = edge.get("edge_id") if isinstance(edge, dict) else None
        site_id = ident.get("static_occurrence_id") if isinstance(ident, dict) else None
        outcome = ident.get("outcome_id") if isinstance(ident, dict) else None
        key = (site_id, outcome) if type(site_id) is int and type(outcome) is int else None
        if key is None or key <= previous_edge or site_id not in sites_by_id:
            raise NativeCarError("edge identity is invalid, duplicated, or unordered")
        if type(edge.get("source")) is not int or not isinstance(edge.get("summary"), dict):
            raise NativeCarError("edge source or summary is invalid")
        previous_edge = key
        edge_ids.add(key)
        outcomes_by_site[site_id] = outcomes_by_site.get(site_id, 0) + 1
    if any((site_id in gap_ids) == (site_id in outcomes_by_site) for site_id in sites_by_id):
        raise NativeCarError("every site must have edges or be explicitly unmodeled")
    header = {key: extraction.get(key) for key in ("schema", "declarations", "architecture")}
    header_hash = hashlib.sha256(json.dumps(header, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    if header_hash != control.get("header_sha256"):
        raise NativeCarError("extraction header digest differs from shard control")
    return ShardRegion(start, end, counts[0], counts[1], counts[2], digest)


def _filter_document(document: dict[str, Any], site_ids: set[int] | None,
                     edge_ids: set[tuple[int, int]] | None) -> dict[str, Any]:
    if site_ids is None and edge_ids is None:
        return document
    payload = document["payload"]
    extraction = payload["extraction"]
    selected = set(site_ids or ())
    if edge_ids is not None:
        selected.update(site for site, _ in edge_ids)
    occurrences = extraction["occurrences"]
    available = {site["static_occurrence_id"] for site in occurrences}
    selected &= available
    new_document = dict(document)
    new_payload = dict(payload)
    new_extraction = dict(extraction)
    new_extraction["occurrences"] = [s for s in occurrences if s["static_occurrence_id"] in selected]
    new_extraction["local_edges"] = [
        edge for edge in extraction["local_edges"]
        if edge["edge_id"]["static_occurrence_id"] in selected
        and (edge_ids is None or (edge["edge_id"]["static_occurrence_id"], edge["edge_id"]["outcome_id"]) in edge_ids)
    ]
    new_extraction["unmodeled"] = [
        site for site in extraction.get("unmodeled", ())
        if site["static_occurrence_id"] in selected
    ]
    new_payload["extraction"] = new_extraction
    new_document["payload"] = new_payload
    # The expression DAG and its local root indices are intentionally reused verbatim.
    return new_document


def read_bundle_slice(path: str | Path, *, region: tuple[int, int],
                      site_ids: set[int] | None = None,
                      edge_ids: set[tuple[int, int]] | None = None,
                      max_shards: int = MAX_SELECTED_SHARDS,
                      max_payload_bytes: int = MAX_SELECTED_BYTES) -> BundleSlice:
    """Select overlapping regions from a native WRUH bundle without loading all payloads."""
    start, end = region
    if type(start) is not int or type(end) is not int or not 0 <= start < end:
        raise NativeCarError("region must be a nonempty nonnegative [start, end) range")
    if type(max_shards) is not int or max_shards < 1 or type(max_payload_bytes) is not int or max_payload_bytes < 1:
        raise NativeCarError("selection limits must be positive integers")
    car = _CarIndex(path)
    if len(car.root_cids) != 1:
        raise NativeCarError("WRUH bundle must have one CAR root")
    root = car.read_control(car.root_cids[0])
    if root.get("schema") != "wruh-fresh-bundle-dag-cbor-v1":
        raise NativeCarError("unsupported WRUH native bundle schema")
    image = root.get("image_sha256")
    if not isinstance(image, str) or len(image) != 64 or any(c not in "0123456789abcdef" for c in image):
        raise NativeCarError("bundle image digest is invalid")
    metadata_cid = _link_bytes(root.get("metadata"), "bundle metadata")
    metadata = car.read_control(metadata_cid)
    if metadata.get("schema") != "wruh-fresh-metadata-dag-cbor-v1":
        raise NativeCarError("bundle links to unsupported metadata schema")
    if metadata.get("image_sha256") != image or metadata.get("payload_codec") != "dag-cbor":
        raise NativeCarError("metadata image digest or payload codec is invalid")
    metadata_payload_cid = _link_bytes(metadata.get("payload"), "metadata payload")
    metadata_size = metadata.get("payload_bytes")
    if type(metadata_size) is not int or metadata_size <= 0:
        raise NativeCarError("metadata payload size is invalid")
    metadata_payload = car.read_block(metadata_payload_cid, max_bytes=MAX_CONTROL_BYTES)
    if len(metadata_payload) != metadata_size:
        raise NativeCarError("metadata payload size differs from metadata control")
    try:
        decoded_metadata = dag_cbor.decode(metadata_payload)
    except Exception as exc:
        raise NativeCarError(f"invalid DAG-CBOR metadata payload: {exc}") from exc
    if not isinstance(decoded_metadata, dict):
        raise NativeCarError("metadata payload must be a DAG-CBOR map")
    links = root.get("shards")
    if not isinstance(links, list):
        raise NativeCarError("bundle shard links are invalid")
    selected: list[tuple[bytes, dict[str, Any]]] = []
    seen = set()
    totals = [0, 0, 0]
    for link in links:
        cid = _link_bytes(link, "bundle shard")
        if cid in seen:
            raise NativeCarError("bundle repeats a shard control CID")
        seen.add(cid)
        control = car.read_control(cid)
        if control.get("schema") != "wruh-fresh-shard-dag-cbor-v1":
            raise NativeCarError("bundle links to an unsupported shard control schema")
        if control.get("image_sha256") != image:
            raise NativeCarError("shard control has a different image digest")
        for index, field in enumerate(("sites", "edges", "unmodeled")):
            count = control.get(field)
            if type(count) is not int or count < 0:
                raise NativeCarError(f"shard {field} count is invalid")
            totals[index] += count
        lo, hi = control.get("start"), control.get("end")
        if type(lo) is not int or type(hi) is not int or not 0 <= lo < hi:
            raise NativeCarError("shard control has an invalid region")
        if lo < end and start < hi:
            selected.append((cid, control))
    if tuple(totals) != tuple(root.get(k) for k in ("sites", "edges", "unmodeled")):
        raise NativeCarError("bundle totals disagree with shard controls")
    if not selected:
        raise NativeCarError("region does not overlap any shard")
    if len(selected) > max_shards:
        raise NativeCarError(f"region selects {len(selected)} shards (limit {max_shards})")
    total_bytes = sum(c.get("payload_bytes", -1) for _, c in selected)
    if any(type(c.get("payload_bytes")) is not int or c["payload_bytes"] <= 0 for _, c in selected):
        raise NativeCarError("selected shard payload size is invalid")
    if total_bytes > max_payload_bytes:
        raise NativeCarError(f"selected payload exceeds {max_payload_bytes} byte limit")

    result = []
    for _, control in selected:
        payload_cid = _link_bytes(control.get("payload"), "shard payload")
        native = car.read_ayxg(payload_cid, control["payload_bytes"])
        region_info = _validate_shard(native.document, control, image)
        result.append(NativeShard(region_info, native.cid_hex,
                                  _filter_document(native.document, site_ids, edge_ids)))
    return BundleSlice(image, metadata_cid.hex(), tuple(result))


def _parse_edge(value: str) -> tuple[int, int]:
    try:
        site, outcome = value.split(":", 1)
        return int(site, 0), int(outcome, 0)
    except (ValueError, TypeError) as exc:
        raise argparse.ArgumentTypeError("edge ID must be SITE:OUTCOME") from exc


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--region", nargs=2, type=lambda x: int(x, 0), required=True,
                        metavar=("START", "END"))
    parser.add_argument("--site-id", action="append", type=lambda x: int(x, 0), default=[])
    parser.add_argument("--edge-id", action="append", type=_parse_edge, default=[])
    args = parser.parse_args()
    result = read_bundle_slice(args.archive, region=tuple(args.region),
                               site_ids=set(args.site_id) or None,
                               edge_ids=set(args.edge_id) or None)
    print(json.dumps({
        "schema": "utem-native-wruh-slice-v1",
        "image_sha256": result.image_sha256,
        "shards": [{"region": [s.region.start, s.region.end], "sites": s.region.sites,
                    "edges": s.region.edges, "unmodeled": s.region.unmodeled,
                    "native_cid": s.cid_hex, "selected_sites": len(s.document["payload"]["extraction"]["occurrences"])}
                   for s in result.shards],
    }, sort_keys=True))


if __name__ == "__main__":
    main()
