#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Validate and run the language-neutral conformance catalog.

The runner deliberately knows nothing about terminal parsing.  Expected results
live in reviewed case files.  This module validates those files, runs one
request against one fresh adapter process, and compares structured results.
"""

from __future__ import annotations

import argparse
import copy
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shlex
import subprocess
import sys
import uuid
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass
from typing import Any


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CONFORMANCE_ROOT = REPOSITORY_ROOT / "conformance"
CONFORMANCE_ROOT = DEFAULT_CONFORMANCE_ROOT
SCHEMA_ROOT = CONFORMANCE_ROOT / "schema" / "v1"
ACTIVE_SCHEMA_REVISION = "v1"


class RunnerError(Exception):
    """A runner failure that should be presented without a traceback."""


class ValidationError(RunnerError):
    """The reviewed catalog or an adapter response is malformed."""


class AdapterError(RunnerError):
    """An adapter could not provide exactly one valid response."""


@dataclass(frozen=True)
class Difference:
    path: str
    expected: Any
    actual: Any


class ComparisonError(RunnerError):
    """Adapter observations differ from a frozen expected result."""

    def __init__(self, difference: Difference) -> None:
        self.difference = difference
        super().__init__(
            f"first difference at {difference.path}: expected "
            f"{render_value(difference.expected)}, got {render_value(difference.actual)}"
        )


@contextmanager
def active_layout(conformance_root: Path, schema_revision: str) -> Iterable[None]:
    """Select one isolated catalog layout for a command or validation pass."""

    global CONFORMANCE_ROOT, SCHEMA_ROOT, ACTIVE_SCHEMA_REVISION
    previous_root, previous_schema_root, previous_revision = (
        CONFORMANCE_ROOT,
        SCHEMA_ROOT,
        ACTIVE_SCHEMA_REVISION,
    )
    CONFORMANCE_ROOT = conformance_root.resolve()
    SCHEMA_ROOT = CONFORMANCE_ROOT / "schema" / schema_revision
    ACTIVE_SCHEMA_REVISION = schema_revision
    try:
        yield
    finally:
        CONFORMANCE_ROOT, SCHEMA_ROOT, ACTIVE_SCHEMA_REVISION = (
            previous_root,
            previous_schema_root,
            previous_revision,
        )


def render_value(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _reject_constant(value: str) -> Any:
    raise ValidationError(f"JSON numeric constant {value!r} is not permitted")


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValidationError(f"duplicate JSON object key {key!r}")
        result[key] = value
    return result


def strict_json_loads(text: str, origin: str) -> Any:
    try:
        return json.loads(
            text,
            object_pairs_hook=_unique_object,
            parse_constant=_reject_constant,
        )
    except json.JSONDecodeError as error:
        raise ValidationError(f"invalid JSON in {origin}: {error.msg} at line {error.lineno}") from error


def read_json(path: Path) -> Any:
    try:
        contents = path.read_text(encoding="utf-8")
    except OSError as error:
        raise ValidationError(f"cannot read {path}: {error}") from error
    return strict_json_loads(contents, str(path))


def require_object(value: Any, context: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise ValidationError(f"{context} must be a JSON object")
    return value


def require_string(value: Any, context: str) -> str:
    if not isinstance(value, str):
        raise ValidationError(f"{context} must be a string")
    return value


def schema_validate(instance: Any, schema_name: str) -> None:
    """Validate an object with the reviewed JSON Schema, when present.

    JSON Schema is intentionally an external *tooling* dependency.  It never
    enters either language implementation.  `uv run --with jsonschema` makes
    the validator available without adding a repository lockfile.
    """

    schema_path = SCHEMA_ROOT / schema_name
    if not schema_path.is_file():
        raise ValidationError(f"required schema is missing: {schema_path}")
    try:
        import jsonschema  # type: ignore[import-not-found]
    except ImportError as error:
        raise ValidationError(
            "JSON Schema validation requires jsonschema. Run this runner with "
            "`uv run --with jsonschema python3 conformance/runner/termprims_conformance.py ...`"
        ) from error
    schema = read_json(schema_path)
    try:
        jsonschema.Draft202012Validator(schema).validate(instance)
    except jsonschema.ValidationError as error:
        pointer = "/".join(str(part) for part in error.absolute_path) or "<root>"
        raise ValidationError(f"schema violation in {schema_name} at {pointer}: {error.message}") from error


def safe_case_path(relative_path: str) -> Path:
    pure = PurePosixPath(relative_path)
    if pure.is_absolute() or ".." in pure.parts or not pure.parts:
        raise ValidationError(f"case path is not repository-relative: {relative_path!r}")
    if pure.parts[0] != "cases" or pure.suffix != ".json":
        raise ValidationError(f"case path must name a JSON file under cases/: {relative_path!r}")
    result = CONFORMANCE_ROOT.joinpath(*pure.parts)
    try:
        result.resolve().relative_to(CONFORMANCE_ROOT.resolve())
    except ValueError as error:
        raise ValidationError(f"case path escapes conformance/: {relative_path!r}") from error
    return result


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


@dataclass(frozen=True)
class Catalog:
    manifest: dict[str, Any]
    cases: dict[str, dict[str, Any]]
    paths: dict[str, Path]


def validate_catalog(
    conformance_root: Path = DEFAULT_CONFORMANCE_ROOT,
    schema_revision: str = "v1",
) -> Catalog:
    """Load and validate the catalog before any adapter is invoked."""

    with active_layout(conformance_root, schema_revision):
        manifest_path = CONFORMANCE_ROOT / "manifest.json"
        manifest = require_object(read_json(manifest_path), str(manifest_path))
        schema_validate(manifest, "manifest.json")
        entries = manifest.get("cases")
        if not isinstance(entries, list):
            raise ValidationError("manifest cases must be an array")
        bootstrap_empty = manifest.get("bootstrap_empty")
        if not isinstance(bootstrap_empty, bool):
            raise ValidationError("manifest bootstrap_empty must be boolean")
        if bootstrap_empty != (len(entries) == 0):
            raise ValidationError("bootstrap_empty must exactly match whether the catalog is empty")

        seen_ids: set[str] = set()
        seen_paths: set[str] = set()
        cases: dict[str, dict[str, Any]] = {}
        paths: dict[str, Path] = {}
        expected_paths: set[Path] = set()
        for index, entry_value in enumerate(entries):
            entry = require_object(entry_value, f"manifest cases[{index}]")
            case_id = require_string(entry.get("id"), f"manifest cases[{index}].id")
            relative_path = require_string(entry.get("path"), f"manifest cases[{index}].path")
            expected_digest = require_string(entry.get("sha256"), f"manifest cases[{index}].sha256")
            if case_id in seen_ids:
                raise ValidationError(f"duplicate manifest case id {case_id!r}")
            if relative_path in seen_paths:
                raise ValidationError(f"duplicate manifest case path {relative_path!r}")
            if len(expected_digest) != 64 or any(c not in "0123456789abcdef" for c in expected_digest):
                raise ValidationError(f"invalid sha256 for case {case_id!r}")
            path = safe_case_path(relative_path)
            if not path.is_file():
                raise ValidationError(f"manifest case is missing: {relative_path}")
            actual_digest = sha256_file(path)
            if actual_digest != expected_digest:
                raise ValidationError(
                    f"digest mismatch for {relative_path}: expected {expected_digest}, got {actual_digest}"
                )
            case = require_object(read_json(path), relative_path)
            schema_validate(case, "case.json")
            if case.get("id") != case_id:
                raise ValidationError(f"case id mismatch in {relative_path}: manifest={case_id!r}")
            if case.get("schema_revision") != manifest.get("schema_revision"):
                raise ValidationError(f"schema revision mismatch in {relative_path}")
            request = require_object(case.get("request"), f"{relative_path}.request")
            if request.get("contract_revision") != manifest.get("contract_revision"):
                raise ValidationError(f"contract revision mismatch in {relative_path}")
            if path.stem != case_id:
                raise ValidationError(f"filename must match case id: {case_id}")
            validate_observations(request, case["expected"])
            cases[case_id] = case
            paths[case_id] = path
            seen_ids.add(case_id)
            seen_paths.add(relative_path)
            expected_paths.add(path.resolve())

        case_root = CONFORMANCE_ROOT / "cases"
        actual_paths = {path.resolve() for path in case_root.rglob("*.json")} if case_root.exists() else set()
        extra = actual_paths - expected_paths
        missing = expected_paths - actual_paths
        if extra:
            raise ValidationError(f"case files absent from manifest: {', '.join(sorted(str(p) for p in extra))}")
        if missing:
            raise ValidationError(f"manifest files absent from catalog: {', '.join(sorted(str(p) for p in missing))}")
        return Catalog(manifest=manifest, cases=cases, paths=paths)


def validate_observations(request: Mapping[str, Any], observations: list[Any]) -> None:
    """Check logical boundaries before normalization can erase evidence."""
    ops = request["ops"]
    if len(observations) != max(1, len(ops)):
        raise ValidationError("expected one observation per logical operation")
    if not ops:
        result = require_object(observations[0], "constructor observation")
        code = result.get("error", {}).get("code")
        allowed_constructor_errors = (
            {"invalid_limits", "invalid_origin", "invalid_dimensions"}
            if request.get("contract_revision") == "v2-draft-05"
            else {"invalid_limits", "invalid_origin"}
        )
        if code not in allowed_constructor_errors:
            raise ValidationError("empty script requires a constructor error")
        return
    if request.get("contract_revision") == "v2-draft-05":
        validate_v2_observations(ops, observations)
        return
    for op, result in zip(ops, observations, strict=True):
        kind = op["op"]
        if kind in {"feed", "finish", "mark_gap"}:
            required = "events"
        elif kind == "assess_paste":
            required = "decision"
        elif kind == "prepare_paste":
            required = "plan"
        else:
            required = "error" if result.get("error", {}).get("code") == "buffer_oversize" else "output_bytes"
        if required not in result:
            raise ValidationError(f"{kind} observation requires {required}")
        for event in result.get("events", []):
            start, end = map(int, event["range"])
            if end < start or end >= 2**64:
                raise ValidationError("invalid event range")
            if event["type"] == "text":
                raw = bytes.fromhex(event["bytes_hex"])
                if not raw or end - start != len(raw):
                    raise ValidationError("text byte length differs from source interval")
                try:
                    raw.decode("utf-8")
                except UnicodeDecodeError as error:
                    raise ValidationError("text event splits a UTF-8 scalar") from error


def validate_v2_observations(ops: Sequence[Any], observations: Sequence[Any]) -> None:
    """Keep runner invariants narrow where Slice 2 schemas own exact detail."""

    for op, raw_result in zip(ops, observations, strict=True):
        operation = require_object(op, "operation")
        result = require_object(raw_result, f"{operation.get('op')} observation")
        kind = operation.get("op")
        if "error" in result:
            continue
        if kind == "feed":
            if not {"offset", "titles"}.issubset(result):
                raise ValidationError("feed observation requires offset and titles")
        elif kind in {"inbound_feed", "inbound_finish"}:
            if not {"inbound_offset", "events", "finished"}.issubset(result):
                raise ValidationError(f"{kind} observation requires inbound_offset, events, and finished")
            for event in result["events"]:
                validate_keystroke_event(event)
        else:
            required = {
                "snapshot": "continuity",
                "keyboard": "main_stack",
                "tick": "delivered",
                "on_title": "delivered",
                "filter_live_handoff": "suppressed",
            }.get(kind, "ok")
            if required not in result:
                raise ValidationError(f"{kind} observation requires {required}")


def validate_keystroke_event(raw_event: Any) -> None:
    event = require_object(raw_event, "inbound event")
    if event.get("type") != "keystrokes":
        return
    event_range = event.get("range")
    if not isinstance(event_range, list) or len(event_range) != 2:
        raise ValidationError("keystrokes event requires a two-item range")
    try:
        start, end = map(int, event_range)
        payload = bytes.fromhex(require_string(event.get("bytes_hex"), "keystrokes bytes_hex"))
    except (TypeError, ValueError) as error:
        raise ValidationError("invalid keystrokes event") from error
    if not payload or end < start or end >= 2**64 or end - start != len(payload):
        raise ValidationError("keystrokes byte length differs from source interval")


def _same_byte_event_metadata(left: Mapping[str, Any], right: Mapping[str, Any]) -> bool:
    excluded = {"range", "bytes_hex"}
    return ({key: value for key, value in left.items() if key not in excluded} ==
            {key: value for key, value in right.items() if key not in excluded})


def normalise_events(events: Sequence[Any]) -> list[Any]:
    """Merge adjacent byte events only within one logical observation."""

    result: list[Any] = []
    for event in events:
        if not isinstance(event, dict):
            result.append(copy.deepcopy(event))
            continue
        current = copy.deepcopy(event)
        if (
            result
            and isinstance(result[-1], dict)
            and result[-1].get("type") in {"text", "keystrokes"}
            and current.get("type") == result[-1].get("type")
            and _same_byte_event_metadata(result[-1], current)
        ):
            previous_range, current_range = result[-1].get("range"), current.get("range")
            if (
                isinstance(previous_range, list)
                and isinstance(current_range, list)
                and len(previous_range) == 2
                and len(current_range) == 2
                and previous_range[1] == current_range[0]
                and isinstance(result[-1].get("bytes_hex"), str)
                and isinstance(current.get("bytes_hex"), str)
            ):
                result[-1]["range"] = [previous_range[0], current_range[1]]
                result[-1]["bytes_hex"] += current["bytes_hex"]
                continue
        result.append(current)
    return result


def normalise_observations(observations: Any) -> Any:
    if not isinstance(observations, list):
        return copy.deepcopy(observations)
    normalised: list[Any] = []
    for observation in observations:
        if isinstance(observation, dict) and isinstance(observation.get("events"), list):
            revised = copy.deepcopy(observation)
            revised["events"] = normalise_events(revised["events"])
            normalised.append(revised)
        else:
            normalised.append(copy.deepcopy(observation))
    return normalised


def first_difference(expected: Any, actual: Any, path: str = "$") -> Difference | None:
    if type(expected) is not type(actual):
        return Difference(path, expected, actual)
    if isinstance(expected, dict):
        expected_keys, actual_keys = list(expected.keys()), list(actual.keys())
        if set(expected_keys) != set(actual_keys):
            return Difference(path + ".keys", sorted(expected_keys), sorted(actual_keys))
        for key in expected_keys:
            difference = first_difference(expected[key], actual[key], f"{path}.{key}")
            if difference is not None:
                return difference
        return None
    if isinstance(expected, list):
        if len(expected) != len(actual):
            return Difference(path + ".length", len(expected), len(actual))
        for index, (left, right) in enumerate(zip(expected, actual, strict=True)):
            difference = first_difference(left, right, f"{path}[{index}]")
            if difference is not None:
                return difference
        return None
    if expected != actual:
        return Difference(path, expected, actual)
    return None


def partition_variants(request: Mapping[str, Any], expected: Any) -> Iterable[tuple[str, dict[str, Any]]]:
    """Yield the required unsplit and legal feed-partition variants."""

    base = copy.deepcopy(dict(request))
    yielded: set[str] = set()

    def yield_once(label: str, candidate: dict[str, Any]) -> Iterable[tuple[str, dict[str, Any]]]:
        # Canonical JSON is only a local deduplication key. Adapter requests
        # retain their original object-key order.
        marker = json.dumps(candidate, sort_keys=True, separators=(",", ":"))
        if marker not in yielded:
            yielded.add(marker)
            yield label, candidate

    yield from yield_once("unsplit", base)
    if _contains_offset_overflow(expected):
        return
    operations = base.get("ops")
    if not isinstance(operations, list):
        return
    feed_indices = [
        index for index, operation in enumerate(operations)
        if isinstance(operation, dict)
        and operation.get("op") in {"feed", "inbound_feed"}
        and isinstance(operation.get("bytes_hex"), str)
    ]
    all_bytewise = copy.deepcopy(base)
    has_bytewise_split = False
    for index in feed_indices:
        payload = operations[index]["bytes_hex"]
        if len(payload) > 2:
            chunks = [payload[offset:offset + 2] for offset in range(0, len(payload), 2)]
            all_bytewise["ops"][index].pop("bytes_hex")
            all_bytewise["ops"][index]["chunks_hex"] = chunks
            has_bytewise_split = True
        for cut in range(2, len(payload), 2):
            variant = copy.deepcopy(base)
            variant["ops"][index].pop("bytes_hex")
            variant["ops"][index]["chunks_hex"] = [payload[:cut], payload[cut:]]
            yield from yield_once(f"{operations[index]['op']}-{index}-cut-{cut // 2}", variant)
    if has_bytewise_split:
        yield from yield_once("all-bytewise", all_bytewise)


def _contains_offset_overflow(value: Any) -> bool:
    if isinstance(value, dict):
        return value.get("code") == "offset_overflow" or any(_contains_offset_overflow(v) for v in value.values())
    if isinstance(value, list):
        return any(_contains_offset_overflow(v) for v in value)
    return False


def parse_adapter(specification: str) -> tuple[str, list[str]]:
    if "=" not in specification:
        raise ValidationError("adapter must use NAME=COMMAND form")
    name, command = specification.split("=", 1)
    if not name or not command:
        raise ValidationError("adapter must use NAME=COMMAND form")
    argv = shlex.split(command)
    if not argv:
        raise ValidationError(f"adapter {name!r} has an empty command")
    return name, argv


def invoke_adapter(argv: Sequence[str], request: Mapping[str, Any], timeout_seconds: float) -> Any:
    """Call a fresh adapter process using the one-request protocol."""

    run_id = str(uuid.uuid4())
    request_payload = {"run_id": run_id, "request": request}
    try:
        completed = subprocess.run(
            list(argv),
            input=json.dumps(request_payload, ensure_ascii=False, separators=(",", ":")) + "\n",
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=timeout_seconds,
            check=False,
            env={"PATH": os.environ.get("PATH", os.defpath), "PYTHONUTF8": "1"},
        )
    except OSError as error:
        raise AdapterError(f"cannot start adapter {argv[0]!r}: {error}") from error
    except subprocess.TimeoutExpired as error:
        raise AdapterError(f"adapter exceeded {timeout_seconds:g}s: {' '.join(argv)}") from error
    if completed.returncode != 0:
        raise AdapterError(
            f"adapter exited {completed.returncode}: {completed.stderr.strip() or '<no stderr>'}"
        )
    lines = [line for line in completed.stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        raise AdapterError(f"adapter must write exactly one JSON response, wrote {len(lines)} nonempty lines")
    response = require_object(strict_json_loads(lines[0], "adapter stdout"), "adapter response")
    try:
        schema_validate(response, "response.json")
    except ValidationError as error:
        raise AdapterError(f"adapter response is invalid: {error}") from error
    if set(response) != {"run_id", "observations"}:
        raise AdapterError("adapter response must contain exactly run_id and observations")
    if response["run_id"] != run_id:
        raise AdapterError("adapter response run_id does not match its request")
    validate_observations(request, response["observations"])
    return response["observations"]


def check_case(case: Mapping[str, Any], adapter_name: str, adapter_argv: Sequence[str], timeout_seconds: float) -> int:
    request = require_object(case.get("request"), f"case {case.get('id')}.request")
    expected = case.get("expected")
    runs = 0
    for partition, variant in partition_variants(request, expected):
        actual = normalise_observations(invoke_adapter(adapter_argv, variant, timeout_seconds))
        difference = first_difference(normalise_observations(expected), actual)
        if difference is not None:
            raise ComparisonError(
                Difference(
                    f"case={case.get('id')} adapter={adapter_name} partition={partition} {difference.path}",
                    difference.expected,
                    difference.actual,
                )
            )
        runs += 1
    return runs


def selected_conformance_root(arguments: argparse.Namespace) -> Path:
    if arguments.conformance_root is not None:
        return Path(arguments.conformance_root)
    if arguments.schema_revision == "v1":
        return DEFAULT_CONFORMANCE_ROOT
    return DEFAULT_CONFORMANCE_ROOT / arguments.schema_revision


def command_validate(arguments: argparse.Namespace) -> int:
    root = selected_conformance_root(arguments)
    with active_layout(root, arguments.schema_revision):
        catalog = validate_catalog(root, arguments.schema_revision)
        print(f"validated {len(catalog.cases)} case(s) against {catalog.manifest['contract_revision']}")
    return 0


def command_invoke(arguments: argparse.Namespace) -> int:
    root = selected_conformance_root(arguments)
    with active_layout(root, arguments.schema_revision):
        request = require_object(strict_json_loads(sys.stdin.read(), "stdin"), "request")
        schema_validate(request, "request.json")
        _name, argv = parse_adapter(arguments.adapter)
        observations = invoke_adapter(argv, request, arguments.timeout)
        print(json.dumps(observations, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
    return 0


def command_check(arguments: argparse.Namespace) -> int:
    root = selected_conformance_root(arguments)
    with active_layout(root, arguments.schema_revision):
        catalog = validate_catalog(root, arguments.schema_revision)
        selected_ids = arguments.case or sorted(catalog.cases)
        unknown = [case_id for case_id in selected_ids if case_id not in catalog.cases]
        if unknown:
            raise ValidationError(f"unknown case id(s): {', '.join(unknown)}")
        adapters = [parse_adapter(specification) for specification in arguments.adapter]
        runs = 0
        for case_id in selected_ids:
            for name, argv in adapters:
                runs += check_case(catalog.cases[case_id], name, argv, arguments.timeout)
        print(f"checked {len(selected_ids)} case(s), {len(adapters)} adapter(s), {runs} invocation(s)")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--schema-revision",
        choices=("v1", "v2"),
        default="v1",
        help="catalog and schema revision to use, default: v1",
    )
    parser.add_argument(
        "--conformance-root",
        default=None,
        help="directory containing manifest.json and schema/, overriding the revision default",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)
    validate = subparsers.add_parser("validate", help="validate catalog and exact manifest coverage")
    validate.set_defaults(handler=command_validate)
    invoke = subparsers.add_parser("invoke", help="invoke one adapter with a request read from stdin")
    invoke.add_argument("--adapter", required=True, help="NAME=COMMAND")
    invoke.add_argument("--timeout", type=float, default=10.0)
    invoke.set_defaults(handler=command_invoke)
    check = subparsers.add_parser("check", help="check frozen cases against one or more adapters")
    check.add_argument("--case", action="append", help="case id, repeatable; defaults to every catalog case")
    check.add_argument("--adapter", action="append", required=True, help="NAME=COMMAND, repeatable")
    check.add_argument("--timeout", type=float, default=10.0)
    check.set_defaults(handler=command_check)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    arguments = parser.parse_args(argv)
    try:
        return arguments.handler(arguments)
    except RunnerError as error:
        print(f"conformance runner: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
