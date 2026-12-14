#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import termprims_conformance as runner


class JsonTests(unittest.TestCase):
    def test_rejects_duplicate_keys(self) -> None:
        with self.assertRaisesRegex(runner.ValidationError, "duplicate JSON"):
            runner.strict_json_loads('{"same": 1, "same": 2}', "test")

    def test_rejects_non_json_number(self) -> None:
        with self.assertRaisesRegex(runner.ValidationError, "not permitted"):
            runner.strict_json_loads('{"n": NaN}', "test")


class NormalisationTests(unittest.TestCase):
    def test_merges_adjacent_text_only(self) -> None:
        events = [
            {"type": "text", "range": ["0", "1"], "bytes_hex": "61"},
            {"type": "text", "range": ["1", "2"], "bytes_hex": "62"},
            {"type": "c0", "range": ["2", "3"], "byte": 10},
            {"type": "text", "range": ["3", "4"], "bytes_hex": "63"},
        ]
        self.assertEqual(
            runner.normalise_events(events),
            [
                {"type": "text", "range": ["0", "2"], "bytes_hex": "6162"},
                {"type": "c0", "range": ["2", "3"], "byte": 10},
                {"type": "text", "range": ["3", "4"], "bytes_hex": "63"},
            ],
        )

    def test_does_not_merge_different_metadata(self) -> None:
        events = [
            {"type": "text", "range": ["0", "1"], "bytes_hex": "61", "generation": "1"},
            {"type": "text", "range": ["1", "2"], "bytes_hex": "62", "generation": "2"},
        ]
        self.assertEqual(runner.normalise_events(events), events)

    def test_merges_adjacent_keystrokes_without_utf8(self) -> None:
        events = [
            {"type": "keystrokes", "range": ["0", "1"], "bytes_hex": "ff"},
            {"type": "keystrokes", "range": ["1", "3"], "bytes_hex": "1b5b"},
        ]
        self.assertEqual(
            runner.normalise_events(events),
            [{"type": "keystrokes", "range": ["0", "3"], "bytes_hex": "ff1b5b"}],
        )

    def test_first_difference_names_path(self) -> None:
        difference = runner.first_difference({"events": [{"type": "text"}]}, {"events": [{"type": "c0"}]})
        self.assertIsNotNone(difference)
        assert difference is not None
        self.assertEqual(difference.path, "$.events[0].type")


class PartitionTests(unittest.TestCase):
    def test_generates_single_cuts_and_bytewise_schedule(self) -> None:
        request = {"ops": [{"op": "feed", "bytes_hex": "616263"}, {"op": "finish"}]}
        variants = dict(runner.partition_variants(request, []))
        self.assertEqual(set(variants), {"unsplit", "feed-0-cut-1", "feed-0-cut-2", "all-bytewise"})
        self.assertEqual(variants["feed-0-cut-1"]["ops"][0]["chunks_hex"], ["61", "6263"])
        self.assertEqual(variants["all-bytewise"]["ops"][0]["chunks_hex"], ["61", "62", "63"])

    def test_skips_partitioning_offset_overflow(self) -> None:
        request = {"ops": [{"op": "feed", "bytes_hex": "6162"}]}
        expected = [{"error": {"code": "offset_overflow"}}]
        variants = list(runner.partition_variants(request, expected))
        self.assertEqual([name for name, _variant in variants], ["unsplit"])

    def test_partitions_inbound_feed_but_not_other_v2_operations(self) -> None:
        request = {
            "ops": [
                {"op": "inbound_feed", "bytes_hex": "1b5b"},
                {"op": "snapshot", "requested_cursor": "0"},
            ]
        }
        variants = dict(runner.partition_variants(request, []))
        self.assertEqual(set(variants), {"unsplit", "inbound_feed-0-cut-1"})
        self.assertEqual(variants["inbound_feed-0-cut-1"]["ops"][0]["chunks_hex"], ["1b", "5b"])
        self.assertNotIn("chunks_hex", variants["inbound_feed-0-cut-1"]["ops"][1])


class Slice2Tests(unittest.TestCase):
    def test_constructor_error_codes_remain_revision_specific(self) -> None:
        with self.assertRaisesRegex(runner.ValidationError, "constructor error"):
            runner.validate_observations(
                {"contract_revision": "v1-draft-07", "ops": []},
                [{"error": {"code": "invalid_dimensions"}}],
            )
        runner.validate_observations(
            {"contract_revision": "v2-draft-05", "ops": []},
            [{"error": {"code": "invalid_dimensions"}}],
        )

    def test_v2_requires_feed_result_shape(self) -> None:
        request = {"contract_revision": "v2-draft-05", "ops": [{"op": "feed", "bytes_hex": "61"}]}
        with self.assertRaisesRegex(runner.ValidationError, "offset and titles"):
            runner.validate_observations(request, [{"ok": True}])

    def test_v2_accepts_arbitrary_closed_non_feed_result(self) -> None:
        request = {"contract_revision": "v2-draft-05", "ops": [{"op": "snapshot"}]}
        runner.validate_observations(request, [{"continuity": "complete"}])

    def test_v2_non_feed_operations_retain_required_success_fields(self) -> None:
        requirements = {
            "keyboard": "main_stack",
            "tick": "delivered",
            "on_title": "delivered",
            "filter_live_handoff": "suppressed",
            "resize": "ok",
        }
        for operation, field in requirements.items():
            with self.subTest(operation=operation):
                request = {"contract_revision": "v2-draft-05", "ops": [{"op": operation}]}
                runner.validate_observations(request, [{field: True}])

    def test_v2_keystrokes_have_byte_exact_ranges(self) -> None:
        request = {"contract_revision": "v2-draft-05", "ops": [{"op": "inbound_feed", "bytes_hex": "ff"}]}
        runner.validate_observations(
            request,
            [{"inbound_offset": "1", "events": [{"type": "keystrokes", "range": ["0", "1"], "bytes_hex": "ff"}], "finished": False}],
        )

    def test_v2_root_is_selected_only_by_explicit_revision(self) -> None:
        v1 = type("Args", (), {"schema_revision": "v1", "conformance_root": None})()
        v2 = type("Args", (), {"schema_revision": "v2", "conformance_root": None})()
        self.assertEqual(runner.selected_conformance_root(v1), runner.DEFAULT_CONFORMANCE_ROOT)
        self.assertEqual(runner.selected_conformance_root(v2), runner.DEFAULT_CONFORMANCE_ROOT / "v2")


class CatalogPathTests(unittest.TestCase):
    def test_rejects_catalog_escape(self) -> None:
        with self.assertRaisesRegex(runner.ValidationError, "repository-relative"):
            runner.safe_case_path("../elsewhere.json")

    def test_sha256_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "case.json"
            path.write_bytes(b"fixture")
            self.assertEqual(
                runner.sha256_file(path),
                "f16d05ec6b29248d2c61adb1e9263f78e4f7bace1b955014a2d17872cfe4064d",
            )


class ProtocolTests(unittest.TestCase):
    def test_bad_text_ranges_cannot_merge_into_a_match(self) -> None:
        for raw in ["", "6162", "c3"]:
            event = {"type": "text", "bytes_hex": raw, "range": ["0", "1"]}
            with self.assertRaises(runner.ValidationError):
                runner.validate_observations({"ops": [{"op": "feed"}]}, [{"events": [event]}])

    @mock.patch.dict("os.environ", {"TEST_PARENT_ONLY": "sentinel"})
    def test_adapter_response_is_schema_validated(self) -> None:
        request = {
            "profile": "unix-pty-xterm-v1",
            "contract_revision": "v1-draft-07",
            "initial_knowledge": "FreshTerminal",
            "initial_offset": "0",
            "c1_mode": "utf8_only",
            "observe_modes": False,
            "limits": {
                "max_csi_params": 16,
                "max_csi_subparams": 16,
                "max_intermediates": 4,
                "max_control_string_bytes": 4096,
                "max_paste_bytes": 1048576,
                "max_buffer_bytes": 16777216,
            },
            "ops": [{"op": "finish"}],
        }
        fixture = Path(__file__).resolve().parent / "test_adapter_fixture.py"
        observations = runner.invoke_adapter([sys.executable, str(fixture)], request, 1.0)
        self.assertEqual(observations, [{"events": [], "offset": "0", "finished": True}])

    def test_adapter_response_requires_exact_fields(self) -> None:
        payload = {"run_id": "run", "observations": [], "extra": True}
        with tempfile.TemporaryDirectory() as temporary:
            script = Path(temporary) / "adapter.py"
            script.write_text(
                "import json, sys\nrequest=json.loads(sys.stdin.readline())\n"
                "print(json.dumps({'run_id': request['run_id'], 'observations': [], 'extra': True}))\n",
                encoding="utf-8",
            )
            with mock.patch.object(runner, "schema_validate"):
                with self.assertRaisesRegex(runner.AdapterError, "exactly"):
                    runner.invoke_adapter(["python3", str(script)], payload, 1.0)


if __name__ == "__main__":
    unittest.main()
