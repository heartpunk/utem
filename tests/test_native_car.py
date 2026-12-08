from __future__ import annotations

import hashlib
import json
import tempfile
import unittest
from pathlib import Path

import dag_cbor
from multiformats import CID
from ayxg.cbor_codec import decode_document, encode_document, loads
from ayxg.expr import TypedExpr

from utem_ingest.native_car import read_bundle_slice, read_native_document, _CarIndex


FIXTURES = Path(__file__).parent / "fixtures"
NATIVE_CAR = FIXTURES / "parse-exp-shard-native.car"
RECEIPT = json.loads((FIXTURES / "parse-exp-shard-native.receipt.json").read_text())


def uvarint(value: int) -> bytes:
    result = bytearray()
    while value >= 0x80:
        result.append((value & 0x7f) | 0x80)
        value >>= 7
    result.append(value)
    return bytes(result)


def cid_for(payload: bytes) -> bytes:
    return b"\x01\x71\x12\x20" + hashlib.sha256(payload).digest()


def section(cid: bytes, payload: bytes) -> bytes:
    return uvarint(len(cid) + len(payload)) + cid + payload


def make_bundle(path: Path, native_payload: bytes) -> None:
    document = decode_document(native_payload)
    payload = document["payload"]
    extraction = payload["extraction"]
    image = payload["image_sha256"]
    sites = extraction["occurrences"]
    edges = extraction["local_edges"]
    gaps = extraction.get("unmodeled", [])
    start, end = RECEIPT["range"]
    start, end = int(start, 0), int(end, 0)
    sites_digest = hashlib.sha256(b"".join(
        site["static_occurrence_id"].to_bytes(8, "big") for site in sites
    )).hexdigest()
    header = {key: extraction.get(key) for key in ("schema", "declarations", "architecture")}
    header_digest = hashlib.sha256(json.dumps(
        header, sort_keys=True, separators=(",", ":")
    ).encode()).hexdigest()

    ayxg_cid = cid_for(native_payload)
    metadata_payload = dag_cbor.encode({"format": "test-metadata"})
    metadata_payload_cid = cid_for(metadata_payload)
    meta_data = dag_cbor.encode({"schema": "wruh-fresh-metadata-dag-cbor-v1",
                                 "image_sha256": image, "payload_codec": "dag-cbor",
                                 "payload": CID.decode(metadata_payload_cid),
                                 "payload_bytes": len(metadata_payload)})
    meta_cid = cid_for(meta_data)
    shard_data = dag_cbor.encode({
        "schema": "wruh-fresh-shard-dag-cbor-v1", "image_sha256": image,
        "start": start, "end": end, "sites": len(sites), "edges": len(edges),
        "unmodeled": len(gaps), "sites_sha256": sites_digest,
        "header_sha256": header_digest, "payload": CID.decode(ayxg_cid),
        "payload_bytes": len(native_payload), "payload_codec": "ayxg-cbor-v1",
    })
    shard_cid = cid_for(shard_data)
    root_data = dag_cbor.encode({
        "schema": "wruh-fresh-bundle-dag-cbor-v1", "image_sha256": image,
        "metadata": CID.decode(meta_cid), "shards": [CID.decode(shard_cid)],
        "sites": len(sites), "edges": len(edges), "unmodeled": len(gaps),
    })
    root_cid = cid_for(root_data)
    header_bytes = dag_cbor.encode({"roots": [CID.decode(root_cid)], "version": 1})
    path.write_bytes(
        uvarint(len(header_bytes)) + header_bytes
        + section(root_cid, root_data)
        + section(meta_cid, meta_data)
        + section(metadata_payload_cid, metadata_payload)
        + section(shard_cid, shard_data)
        + section(ayxg_cid, native_payload)
    )


class NativeCarTests(unittest.TestCase):
    def test_real_fixture_cid_typed_content_and_expression_indices(self):
        indexed = read_native_document(NATIVE_CAR)
        self.assertEqual(indexed.cid_hex, RECEIPT["native_cid_hex"])
        document = indexed.document
        self.assertEqual(document["schema"], "ayxg-artifact-dag-v1")
        self.assertEqual(document["expression_dag"]["encoding"], "typed-expr-roots-dag-v1")
        self.assertEqual(len(document["expression_dag"]["nodes"]), 31028)
        self.assertEqual(len(document["expression_dag"]["roots"]), 22019)

        extraction = document["payload"]["extraction"]
        self.assertEqual(len(extraction["occurrences"]), RECEIPT["sites"])
        self.assertEqual(len(extraction["local_edges"]), RECEIPT["edges"])
        self.assertEqual(len(extraction.get("unmodeled", [])), RECEIPT["unmodeled"])
        first_guard = extraction["local_edges"][0]["summary"]["guard"]
        self.assertEqual(first_guard, {"$expr": 0})
        root_index = first_guard["$expr"]
        self.assertLess(root_index, len(document["expression_dag"]["roots"]))
        node_index = document["expression_dag"]["roots"][root_index]
        self.assertLess(node_index, len(document["expression_dag"]["nodes"]))
        self.assertIn("op", document["expression_dag"]["nodes"][node_index])

        # The typed API validates operator/sort/arity metadata without replacing
        # the indexed document returned above.
        raw = _CarIndex(NATIVE_CAR).read_block(bytes.fromhex(indexed.cid_hex))
        self.assertEqual(encode_document(decode_document(raw)), raw)
        typed = loads(raw)
        self.assertIsInstance(typed["extraction"]["local_edges"][0]["summary"]["guard"], TypedExpr)

    def test_bundle_selects_native_payload_and_preserves_indices(self):
        car = _CarIndex(NATIVE_CAR)
        native_payload = car.read_block(car.root_cids[0])
        full = decode_document(native_payload)
        extraction = full["payload"]["extraction"]
        first_site = extraction["occurrences"][0]["static_occurrence_id"]
        first_edge = extraction["local_edges"][0]["edge_id"]
        first_edge_id = (first_edge["static_occurrence_id"], first_edge["outcome_id"])
        with tempfile.TemporaryDirectory() as directory:
            staged = Path(directory) / "native-bundle.car"
            make_bundle(staged, native_payload)
            selected = read_bundle_slice(
                staged, region=(int(RECEIPT["range"][0], 0), int(RECEIPT["range"][1], 0)),
                site_ids={first_site}, edge_ids={first_edge_id},
            )
        self.assertEqual(len(selected.shards), 1)
        shard = selected.shards[0]
        self.assertEqual(shard.cid_hex, RECEIPT["native_cid_hex"])
        self.assertEqual(shard.region.sites, RECEIPT["sites"])
        self.assertEqual(shard.region.edges, RECEIPT["edges"])
        self.assertEqual(len(shard.document["payload"]["extraction"]["occurrences"]), 1)
        self.assertEqual(len(shard.document["payload"]["extraction"]["local_edges"]), 1)
        self.assertEqual(shard.document["payload"]["extraction"]["local_edges"][0]["edge_id"], first_edge)
        self.assertEqual(shard.document["expression_dag"], full["expression_dag"])

    def test_unmodeled_site_status_survives_native_selection(self):
        car = _CarIndex(NATIVE_CAR)
        document = decode_document(car.read_block(car.root_cids[0]))
        extraction = document["payload"]["extraction"]
        site = extraction["occurrences"][0]
        site_id = site["static_occurrence_id"]
        extraction["local_edges"] = [edge for edge in extraction["local_edges"]
                                      if edge["edge_id"]["static_occurrence_id"] != site_id]
        extraction["unmodeled"] = [site]
        native_payload = encode_document(document)
        with tempfile.TemporaryDirectory() as directory:
            staged = Path(directory) / "native-gap.car"
            make_bundle(staged, native_payload)
            selected = read_bundle_slice(
                staged, region=(int(RECEIPT["range"][0], 0), int(RECEIPT["range"][1], 0)),
                site_ids={site_id},
            )
        payload = selected.shards[0].document["payload"]["extraction"]
        self.assertEqual([s["static_occurrence_id"] for s in payload["unmodeled"]], [site_id])
        self.assertEqual(payload["local_edges"], [])


if __name__ == "__main__":
    unittest.main()
