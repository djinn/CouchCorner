# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""CouchCorner conformance runner.

Executes the canonical YAML cases (SPECS section 29) against any server that speaks the
Couchbase binary protocol, records what the client observed, and classifies the result. When a
reference server is configured the same sequence runs against both and the observations are
compared by `comparator.py` (SPECS section 30).

The runner never imports server code. It knows the wire protocol only through `memcached.py`.
"""

import argparse
import base64
import json
import os
import socket
import sys
import time
import traceback
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

import yaml

import comparator
import memcached
import normalise
import query

ROOT = Path(__file__).resolve().parent
CASE_DIR = ROOT / "cases"
REPORT_DIR = ROOT / "reports"

# The features this client negotiates. A case may negotiate a different set in a `hello` step;
# the connection itself asks for the features the operation set relies on.
BASE_FEATURES = [0x01, 0x03, 0x04, 0x06, 0x07, 0x08, 0x0B, 0x11, 0x12]

MUTATIONS = {
    "upsert",
    "insert",
    "replace",
    "remove",
    "touch",
    "increment",
    "decrement",
    "append",
    "prepend",
}

DOCUMENT_OPS = MUTATIONS | {"get", "getk", "get_and_touch"}

OPERATIONS = {
    "query",
    "sleep",
    "noop",
    "version",
    "hello",
    "list_mechs",
    "error_map",
    "cluster_config",
    "select_bucket",
    "unknown_opcode",
    "get_random_key",
    "get",
    "getk",
    "upsert",
    "insert",
    "replace",
    "remove",
    "touch",
    "get_and_touch",
    "increment",
    "decrement",
    "append",
    "prepend",
    "pipeline",
    "subdoc_get",
    "subdoc_exists",
    "subdoc_get_count",
    "subdoc_dict_add",
    "subdoc_dict_upsert",
    "subdoc_replace",
    "subdoc_delete",
    "subdoc_array_push_last",
    "subdoc_array_push_first",
    "subdoc_array_insert",
    "subdoc_array_add_unique",
    "subdoc_counter",
    "subdoc_multi_lookup",
    "subdoc_multi_mutation",
}

SUBDOC_LOOKUPS = {"subdoc_get", "subdoc_exists", "subdoc_get_count"}

STATUSES = {
    "PASS",
    "FAIL",
    "UNSUPPORTED",
    "NOT_APPLICABLE",
    "BLOCKED",
    "NOT_RUN",
    "REFERENCE_FAILURE",
    "FLAKY",
}


class CaseError(Exception):
    """A case is malformed or uses an operation the runner does not implement."""


class Blocked(Exception):
    """The server could not be reached or would not let us start."""


@dataclass
class StepResult:
    index: int
    operation: str
    status: str = "NOT_RUN"
    code: int = None
    ok: bool = False
    cas: int = None
    flags: int = None
    datatype: int = None
    key: str = None
    value: object = None
    raw: bytes = None
    captures: dict = field(default_factory=dict)
    failures: list = field(default_factory=list)
    duration_ms: float = 0.0
    note: str = None
    # Metrics are deliberately absent from `record`/`as_dict`: timings vary between runs and
    # between servers, so they can only ever be asserted on the target, never compared.
    metrics: dict = None

    def record(self):
        """The projection the differential comparator sees."""
        return {
            "operation": self.operation,
            "status": self.status,
            "code": self.code,
            "flags": self.flags,
            "datatype": self.datatype,
            "key": self.key,
            "value": self.value,
            "cas": self.cas,
        }

    def as_dict(self):
        data = self.record()
        data.update(
            {
                "index": self.index,
                "duration_ms": round(self.duration_ms, 3),
                "captures": {k: printable(v) for k, v in self.captures.items()},
                "failures": self.failures,
            }
        )
        if self.note:
            data["note"] = self.note
        return data


@dataclass
class CaseRun:
    case: dict
    steps: list = field(default_factory=list)
    failures: list = field(default_factory=list)
    invariants: list = field(default_factory=list)
    status: str = "NOT_RUN"
    duration_ms: float = 0.0
    error: str = None
    reference: "CaseRun" = None
    differences: list = field(default_factory=list)

    @property
    def records(self):
        return [step.record() for step in self.steps]

    def as_dict(self):
        data = {
            "id": self.case.get("id"),
            "suite": suite_of(self.case),
            "component": self.case.get("component"),
            "feature": self.case.get("feature"),
            "priority": self.case.get("priority"),
            "status": self.status,
            "duration_ms": round(self.duration_ms, 3),
            "steps": [step.as_dict() for step in self.steps],
            "failures": self.failures,
            "invariants": self.invariants,
        }
        if self.error:
            data["error"] = self.error
        if self.differences:
            data["differential"] = [d.as_dict() for d in self.differences]
        if self.reference is not None:
            data["reference"] = {
                "status": self.reference.status,
                "failures": self.reference.failures,
            }
        return data


def printable(value):
    if isinstance(value, bytes):
        return {"b64": base64.b64encode(value).decode()}
    return value


def suite_of(case):
    return case.get("suite") or case.get("_suite")


# ---------------------------------------------------------------------------
# case loading


def load_cases(suites=None, ids=None):
    cases = []
    for path in sorted(CASE_DIR.rglob("*.yaml")):
        suite = path.parent.name
        if suites and suite not in suites:
            continue
        with path.open("r", encoding="utf-8") as handle:
            try:
                case = yaml.safe_load(handle)
            except yaml.YAMLError as error:
                raise CaseError("%s: %s" % (path, error))
        if not isinstance(case, dict):
            raise CaseError("%s: a case must be a mapping" % path)
        case["_suite"] = suite
        case["_path"] = str(path.relative_to(ROOT))
        case.setdefault("id", "%s/%s" % (suite, path.stem))
        if ids and not any(fragment in case["id"] for fragment in ids):
            continue
        cases.append(case)
    return cases


def validate_case(case):
    errors = []
    if not case.get("id"):
        errors.append("missing id")
    if not case.get("steps"):
        errors.append("missing steps")
    for index, step in enumerate(case.get("steps") or []):
        if not isinstance(step, dict) or not step.get("operation"):
            errors.append("step %d has no operation" % index)
        elif step["operation"] not in OPERATIONS and case.get("support") != "unsupported":
            # A case declared UNSUPPORTED documents behaviour the target does not implement yet;
            # its steps name operations the runner will grow when the feature lands.
            errors.append("step %d: unknown operation %s" % (index, step["operation"]))
    for name in case.get("invariants") or []:
        if name not in INVARIANTS:
            errors.append("unknown invariant %s" % name)
    if errors:
        raise CaseError("%s: %s" % (case.get("_path", case.get("id")), "; ".join(errors)))


# ---------------------------------------------------------------------------
# execution


class InvariantTracker:
    """Checks the named invariants as the case runs (SPECS section 29 `invariants`)."""

    def __init__(self, names):
        self.names = list(names or [])
        self.problems = []
        self.cas_by_key = {}
        self.seen_cas = {}

    def needs_snapshot(self, step):
        if not self.names:
            return False
        return step["operation"] in MUTATIONS and step.get("key") is not None

    def observe(self, step, result, before, after):
        key = step.get("key")
        operation = step["operation"]

        if "successful_mutation_changes_cas" in self.names and result.ok:
            if before is not None and before["status"] == "SUCCESS":
                if result.cas == before["cas"]:
                    self.problems.append(
                        "%s on %r succeeded without changing CAS" % (operation, key)
                    )
            elif result.cas in (None, 0) and operation != "remove":
                self.problems.append("%s on %r returned no CAS" % (operation, key))

        if "failed_mutation_does_not_change_document" in self.names and not result.ok:
            if before is None:
                return
            if before["status"] == "SUCCESS":
                if after is None or after["status"] != "SUCCESS":
                    self.problems.append(
                        "%s on %r failed but the document is no longer readable"
                        % (operation, key)
                    )
                elif (
                    after["raw"] != before["raw"]
                    or after["flags"] != before["flags"]
                    or after["cas"] != before["cas"]
                ):
                    self.problems.append(
                        "%s on %r failed but changed the document (CAS %s -> %s)"
                        % (operation, key, before["cas"], after["cas"])
                    )
            elif after is not None and after["status"] == "SUCCESS":
                self.problems.append(
                    "%s on %r failed but created a document" % (operation, key)
                )

        if (
            "cas_values_are_unique" in self.names
            and result.ok
            and result.cas
            and operation in MUTATIONS
        ):
            if result.cas in self.seen_cas:
                self.problems.append(
                    "CAS %s was returned by two mutations (%s and %s)"
                    % (result.cas, self.seen_cas[result.cas], operation)
                )
            else:
                self.seen_cas[result.cas] = operation

        if result.ok and step.get("key") is not None:
            self.cas_by_key[step["key"]] = result.cas


INVARIANTS = {
    "successful_mutation_changes_cas",
    "failed_mutation_does_not_change_document",
    "cas_values_are_unique",
}


class Executor:
    def __init__(self, client, case, options):
        self.client = client
        self.case = case
        self.options = options
        self.vars = {}
        self.tracker = InvariantTracker(case.get("invariants"))

    def run(self):
        started = time.monotonic()
        steps = []
        failures = []

        for index, raw_step in enumerate(self.case["steps"]):
            try:
                step = self.substitute(raw_step)
            except KeyError as error:
                failures.append("step %d: unresolved variable %s" % (index, error))
                steps.append(StepResult(index=index, operation=raw_step.get("operation"), failures=[str(error)]))
                break

            before = self.snapshot(step) if self.tracker.needs_snapshot(step) else None
            result = self.execute(index, step)
            after = self.snapshot(step) if before is not None else None

            result.failures = self.check(step, result)
            failures.extend("step %d: %s" % (index, text) for text in result.failures)

            self.tracker.observe(step, result, before, after)
            steps.append(result)

            if self.options.fail_fast and result.failures:
                break

        duration = (time.monotonic() - started) * 1000
        return CaseRun(
            case=self.case,
            steps=steps,
            failures=failures,
            invariants=list(self.tracker.problems),
            duration_ms=duration,
        )

    # -- substitution -------------------------------------------------------

    def substitute(self, value):
        if isinstance(value, str):
            whole = value
            if whole.startswith("${") and whole.endswith("}") and whole.count("${") == 1:
                name = whole[2:-1]
                if name in self.vars:
                    return self.vars[name]
                raise KeyError(name)
            for name, replacement in self.vars.items():
                if "${%s}" % name in value:
                    value = value.replace("${%s}" % name, str(replacement))
            if "${" in value:
                raise KeyError(value)
            return value
        if isinstance(value, dict):
            return {key: self.substitute(item) for key, item in value.items()}
        if isinstance(value, list):
            return [self.substitute(item) for item in value]
        return value

    # -- snapshots ----------------------------------------------------------

    def snapshot(self, step):
        key = step.get("key")
        if key is None:
            return None
        response = self.client.get(key)
        if response.status == 0:
            return {
                "status": "SUCCESS",
                "cas": response.cas,
                "raw": response.value,
                "flags": response.flags(),
            }
        return {"status": response.status_name, "cas": None, "raw": None, "flags": None}

    # -- operations ---------------------------------------------------------

    def execute(self, index, step):
        started = time.monotonic()
        operation = step["operation"]

        if operation == "query":
            return self.run_query(index, step)

        try:
            result = self.dispatch(index, step)
        except memcached.ProtocolError as error:
            result = StepResult(index=index, operation=operation, status="PROTOCOL_ERROR")
            result.failures = ["protocol error: %s" % error]
        except OSError as error:
            raise Blocked("socket error during %s: %s" % (operation, error))
        except ValueError as error:
            result = StepResult(index=index, operation=operation, status="CASE_ERROR")
            result.failures = [str(error)]

        result.duration_ms = (time.monotonic() - started) * 1000
        return result

    def dispatch(self, index, step):
        operation = step["operation"]
        client = self.client
        key = step.get("key")

        if operation == "sleep":
            time.sleep(float(step.get("seconds", 1)))
            return StepResult(index=index, operation="sleep", status="SUCCESS", note="slept")

        if operation == "noop":
            return self.from_response(index, "noop", client.noop(), step)

        if operation == "version":
            return self.from_response(index, "version", client.raw(memcached.OP["version"]), step)

        if operation == "hello":
            features = [int(feature) for feature in step.get("features", BASE_FEATURES)]
            response = client.raw(
                memcached.OP["hello"],
                key=b"conformance",
                value=b"".join(int(feature).to_bytes(2, "big") for feature in features),
            )
            result = self.from_response(index, "hello", response, step)
            if response.status == 0:
                granted = [
                    int.from_bytes(response.value[i : i + 2], "big")
                    for i in range(0, len(response.value), 2)
                ]
                result.value = granted
            return result

        if operation == "list_mechs":
            response = client._request(memcached.OP["sasl_list_mechs"])
            result = self.from_response(index, "list_mechs", response, step)
            if response.status == 0:
                result.value = response.value.decode().split(" ")
            return result

        if operation == "error_map":
            return self.from_response(index, "error_map", client.get_error_map(), step)

        if operation == "cluster_config":
            return self.from_response(index, "cluster_config", client.get_cluster_config(), step)

        if operation == "select_bucket":
            # Deliberately not `Client.select_bucket`, which raises on failure: a case may
            # expect the selection to be refused.
            return self.from_response(
                index,
                "select_bucket",
                client._request(memcached.OP["select_bucket"], key=step["bucket"]),
                step,
            )

        if operation == "unknown_opcode":
            opcode = int(step.get("opcode", 0xEB))
            return self.from_response(index, "unknown_opcode", client.raw(opcode), step)

        if operation == "get_random_key":
            return self.from_response(index, "get_random_key", client.get_random_key(), step)

        if operation in ("get", "getk"):
            response = client.get(key) if operation == "get" else client.getk(key)
            return self.from_response(index, operation, response, step)

        if operation in ("upsert", "insert", "replace"):
            value, datatype = document_value(step)
            flags = int(step.get("flags", 0))
            expiry = int(step.get("expiry", 0))
            cas = int(step.get("cas", 0))
            if operation == "upsert":
                response = client.set(key, value, flags=flags, expiry=expiry, cas=cas, datatype=datatype)
            elif operation == "insert":
                response = client.add(key, value, flags=flags, expiry=expiry, datatype=datatype)
            else:
                response = client.replace(
                    key, value, cas=cas, flags=flags, expiry=expiry, datatype=datatype
                )
            return self.from_response(index, operation, response, step)

        if operation == "remove":
            return self.from_response(
                index, "remove", client.delete(key, cas=int(step.get("cas", 0))), step
            )

        if operation == "touch":
            return self.from_response(
                index,
                "touch",
                client.touch(key, int(step.get("expiry", 0)), cas=int(step.get("cas", 0))),
                step,
            )

        if operation == "get_and_touch":
            return self.from_response(
                index,
                "get_and_touch",
                client.get_and_touch(key, int(step.get("expiry", 0))),
                step,
            )

        if operation in ("increment", "decrement"):
            response = client.counter(
                key,
                delta=int(step.get("delta", 1)),
                initial=int(step.get("initial", 0)),
                expiry=int(step.get("expiry", 0)),
                decrement=operation == "decrement",
            )
            result = self.from_response(index, operation, response, step)
            if response.status == 0:
                result.value = response.counter()
            return result

        if operation in ("append", "prepend"):
            value, _ = document_value(step)
            response = (
                client.append(key, value, cas=int(step.get("cas", 0)))
                if operation == "append"
                else client.prepend(key, value, cas=int(step.get("cas", 0)))
            )
            return self.from_response(index, operation, response, step)

        if operation == "pipeline":
            return self.run_pipeline(index, step)

        if operation.startswith("subdoc_"):
            return self.run_subdoc(index, step)

        raise CaseError("unknown operation %r" % operation)

    def run_subdoc(self, index, step):
        client = self.client
        operation = step["operation"]

        if operation == "subdoc_multi_lookup":
            response = client.subdoc_multi_lookup(step["key"], step["operations"])
            result = self.from_response(index, operation, response, step)
            raw = memcached.parse_lookup_results(response.value)
            results = []

            for item, spec in zip(raw, step["operations"]):
                results.append(
                    {
                        "status": item["status"],
                        "value": decode_subdoc_value(spec["op"], item["value"]),
                    }
                )

            result.value = results
            return result

        if operation == "subdoc_multi_mutation":
            ops = []
            for spec in step["operations"]:
                encoded = b""
                if "value" in spec:
                    encoded = json.dumps(spec["value"], separators=(",", ":")).encode()
                ops.append({"op": spec["op"], "path": spec["path"], "value": encoded, "flags": spec.get("flags", 0)})

            response = client.subdoc_multi_mutation(
                step["key"], ops, expiry=int(step.get("expiry", 0))
            )
            result = self.from_response(index, operation, response, step)

            if response.status == 0:
                result.value = parse_mutation_results(response.value)
            else:
                index_byte, status = struct_unpack_error(response.value)
                result.value = {"index": index_byte, "status": memcached.STATUS.get(status, status)}
            return result

        value = None
        if operation == "subdoc_counter":
            value = json.dumps(step.get("delta", step.get("value", 1))).encode()
        elif "value" in step:
            value = json.dumps(step["value"], separators=(",", ":"), ensure_ascii=False).encode()

        response = client.subdoc(
            operation,
            step["key"],
            step["path"],
            value=value,
            flags=int(step.get("flags", 0)),
            expiry=int(step.get("expiry", 0)),
        )
        result = self.from_response(index, operation, response, step)
        if response.status == 0:
            result.value = decode_subdoc_value(operation, response.value)
        return result

    def run_query(self, index, step):
        result = StepResult(index=index, operation="query")

        try:
            status_code, body = self.client.execute(
                step["statement"],
                args=step.get("args"),
                readonly=step.get("readonly"),
                context=step.get("query_context"),
                timeout=step.get("timeout"),
            )
        except query.QueryError as error:
            raise Blocked(str(error))

        if status_code == 200:
            result.status = "SUCCESS"
            result.value = body.get("results")
            result.metrics = body.get("metrics") or {}
            result.note = result.metrics.get("elapsedTime")
        else:
            error_body = (body.get("errors") or [{}])[0]
            result.code = error_body.get("code")
            # The error *text* is server-specific; the error *category* is not. Encoding the
            # code in the status makes the comparator compare a category and ignore prose.
            result.status = "ERROR_%s" % result.code
            result.value = None

        return result

    def run_pipeline(self, index, step):
        requests = []
        for request in step["requests"]:
            request = self.substitute(request)
            value, datatype = document_value(request) if "value" in request else (b"", 0)
            extras = b""
            if request["operation"] in ("set", "add", "replace"):
                extras = (int(request.get("flags", 0)).to_bytes(4, "big") +
                          int(request.get("expiry", 0)).to_bytes(4, "big"))
            requests.append(
                {
                    "operation": request["operation"],
                    "quiet": request.get("quiet", False),
                    "key": request.get("key", b""),
                    "value": value,
                    "extras": extras,
                    "cas": int(request.get("cas", 0)),
                    "datatype": datatype,
                    "collection_id": self.client.collection_id,
                }
            )

        responses = self.client.pipeline(requests, terminator=step.get("terminator", "noop"))
        result = StepResult(index=index, operation="pipeline", status="SUCCESS", ok=True)
        result.value = [
            {
                "opcode": response.opcode,
                "operation": opcode_name(response.opcode),
                "status": response.status_name,
                "code": response.status,
                "key": response.key.decode("utf-8", "replace") if response.key else None,
                "cas": response.cas,
            }
            for response in responses
        ]
        if step.get("expect_status_sequence"):
            result.status = "SUCCESS"
        return result

    def from_response(self, index, operation, response, step):
        result = StepResult(
            index=index,
            operation=operation,
            status=response.status_name,
            code=response.status,
            ok=response.status == 0,
            cas=response.cas or None,
            key=response.key.decode("utf-8", "replace") if response.key else None,
        )
        if response.extras:
            result.flags = response.flags()
        result.datatype = response.datatype

        # A GET-style response carries the document; keep both projections.
        if operation in ("get", "getk", "get_and_touch"):
            result.raw = response.value
            result.value = normalise.decode_value(response.value)
        elif operation in ("error_map", "cluster_config"):
            result.raw = response.value
            try:
                result.value = json.loads(response.value.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                result.value = {"__raw__": base64.b64encode(response.value).decode()}
        elif operation == "version":
            result.value = response.value.decode("utf-8", "replace")

        return result

    # -- expectations -------------------------------------------------------

    def check(self, step, result):
        failures = []

        def fail(message):
            failures.append(message)

        if "expect_error" in step:
            expected = step["expect_error"]
            accepted = memcached.ALIASES.get(expected, {expected})
            if result.status not in accepted:
                fail("expected error %s, got %s" % (expected, result.status))

        if "expect_status" in step:
            expected = step["expect_status"]
            if isinstance(expected, int):
                if result.code != expected:
                    fail("expected status code %s, got %s" % (expected, result.status))
            elif result.status != expected:
                fail("expected status %s, got %s" % (expected, result.status))

        if step.get("expect_missing"):
            if result.status != "KEY_ENOENT":
                fail("expected KEY_ENOENT, got %s" % result.status)

        if "expect_results" in step and result.value != step["expect_results"]:
            fail("results differ: expected %r, got %r" % (step["expect_results"], result.value))

        if "expect_result_count" in step and len(result.value or []) != step["expect_result_count"]:
            fail("expected %s results, got %s" % (step["expect_result_count"], len(result.value or [])))

        if "expect_mutation_count" in step:
            actual = (result.metrics or {}).get("mutationCount")
            if actual != step["expect_mutation_count"]:
                fail("expected mutationCount %s, got %s" % (step["expect_mutation_count"], actual))

        if "expect_error_code" in step and result.code != step["expect_error_code"]:
            fail("expected error code %s, got %s (%s)" % (step["expect_error_code"], result.code, result.status))

        if "expect" in step and result.value != step["expect"]:
            fail("document differs: expected %r, got %r" % (step["expect"], result.value))

        if "expect_value_b64" in step:
            expected = normalise.b64decode(step["expect_value_b64"])
            if result.raw != expected:
                fail("body differs: expected %s, got %r" % (step["expect_value_b64"], printable(result.raw)))

        if "expect_flags" in step and result.flags != step["expect_flags"]:
            fail("expected flags %s, got %s" % (step["expect_flags"], result.flags))

        if "expect_key" in step and result.key != step["expect_key"]:
            fail("expected key echo %r, got %r" % (step["expect_key"], result.key))

        if "expect_granted" in step:
            granted = set(result.value or [])
            missing = sorted(set(step["expect_granted"]) - granted)
            if missing:
                fail("features not granted: %s" % missing)

        if "expect_not_granted" in step:
            granted = set(result.value or [])
            unexpected = sorted(set(step["expect_not_granted"]) & granted)
            if unexpected:
                fail("features granted but not implemented: %s" % unexpected)

        if "expect_mechs_include" in step:
            offered = set(result.value or [])
            missing = [name for name in step["expect_mechs_include"] if name not in offered]
            if missing:
                fail("mechanisms not advertised: %s" % missing)

        if "expect_mechs_known" in step:
            known = set(step["expect_mechs_known"])
            unknown = sorted(set(result.value or []) - known)
            if unknown:
                fail("advertised mechanisms not in the implemented set: %s" % unknown)

        if "expect_json_keys" in step:
            if not isinstance(result.value, dict):
                fail("response is not a JSON object")
            else:
                missing = [key for key in step["expect_json_keys"] if key not in result.value]
                if missing:
                    fail("missing JSON fields: %s" % missing)

        if "expect_json_field" in step:
            for path, expected in step["expect_json_field"].items():
                actual = dig(result.value, path)
                if actual != expected:
                    fail("field %s: expected %r, got %r" % (path, expected, actual))

        if "expect_status_sequence" in step:
            expected = list(step["expect_status_sequence"])
            actual = [entry["status"] for entry in result.value or []]
            if actual != expected:
                fail("response sequence differs: expected %s, got %s" % (expected, actual))

        if "expect_results" in step:
            expected = step["expect_results"]
            if result.value != expected:
                fail("results differ: expected %r, got %r" % (expected, result.value))

        if "expect_failure_index" in step:
            actual = (result.value or {}).get("index") if isinstance(result.value, dict) else None
            if actual != step["expect_failure_index"]:
                fail("expected failure index %s, got %s" % (step["expect_failure_index"], actual))

        if "expect_opcode_sequence" in step:
            expected = list(step["expect_opcode_sequence"])
            actual = [entry["operation"] for entry in result.value or []]
            if actual != expected:
                fail("opcode sequence differs: expected %s, got %s" % (expected, actual))

        if not failures:
            self.capture(step, result)

        return failures

    def capture(self, step, result):
        # SPECS section 29: `capture: {cas: initial_cas}` reads the field named by the key and
        # binds it to the variable named by the value.
        for field, name in (step.get("capture") or {}).items():
            if field == "cas":
                value = result.cas
            elif field == "value":
                value = result.value
            elif field == "value_b64":
                value = base64.b64encode(result.raw or b"").decode()
            elif field == "flags":
                value = result.flags
            elif field == "key":
                value = result.key
            elif field == "status":
                value = result.status
            else:
                raise CaseError("unknown capture field %r" % field)
            self.vars[name] = value
            result.captures[name] = value


def struct_unpack_error(value):
    if len(value) >= 3:
        return value[0], int.from_bytes(value[1:3], "big")
    return None, None


def decode_subdoc_value(operation, raw):
    if operation in ("subdoc_exists", "subdoc_delete", "subdoc_dict_add", "subdoc_dict_upsert",
                     "subdoc_replace", "subdoc_array_push_last", "subdoc_array_push_first",
                     "subdoc_array_insert", "subdoc_array_add_unique"):
        return None

    if raw is None:
        return None

    if operation == "subdoc_get_count":
        try:
            return int(raw)
        except (TypeError, ValueError):
            return None

    if operation == "subdoc_counter":
        try:
            return int(raw)
        except (TypeError, ValueError):
            return None

    try:
        return json.loads(raw.decode())
    except (UnicodeDecodeError, json.JSONDecodeError):
        return {"b64": base64.b64encode(raw).decode()}


def parse_mutation_results(body):
    results = []
    while body:
        index, status, length = body[0], int.from_bytes(body[1:3], "big"), int.from_bytes(body[3:7], "big")
        value = body[7 : 7 + length]
        results.append({"index": index, "status": memcached.STATUS.get(status, status), "value": value.decode("utf-8", "replace")})
        body = body[7 + length :]
    return results


def dig(value, path):
    current = value
    for part in path.split("."):
        if not isinstance(current, dict) or part not in current:
            return None
        current = current[part]
    return current


def opcode_name(opcode):
    for name, code in memcached.OP.items():
        if code == opcode:
            return name
    return "0x%02X" % opcode


def document_value(step):
    if "value_b64" in step:
        return normalise.b64decode(step["value_b64"]), int(step.get("datatype", 0))
    if "value" not in step:
        return b"", 0
    value = step["value"]
    datatype = step.get("datatype")
    if datatype == "raw":
        return (value.encode() if isinstance(value, str) else bytes(value)), 0
    if datatype is not None and int(datatype) == 0:
        return (value.encode() if isinstance(value, str) else bytes(value)), 0
    return normalise.encode_value(value)


# ---------------------------------------------------------------------------
# connection


def parse_endpoint(text):
    if not text:
        return None
    text = text.replace("couchbase://", "").replace("cbmemcached://", "")
    if ":" in text:
        host, port = text.rsplit(":", 1)
        return host, int(port)
    return text, 11210


def parse_query_endpoint(value, kv_endpoint):
    if value:
        return parse_endpoint(value)
    return kv_endpoint[0], 8093


def connect(options, case):
    host, port = options.endpoint
    try:
        client = memcached.Client(host, port, timeout=options.timeout)
        client.hello(BASE_FEATURES)
        setup = case.get("setup") or {}
        if setup.get("authenticated", True):
            client.authenticate(options.user, options.password)
            client.select_bucket(setup.get("bucket", options.bucket))
        return client
    except (OSError, memcached.ProtocolError) as error:
        raise Blocked("%s:%s: %s" % (host, port, error))


# ---------------------------------------------------------------------------
# orchestration


def uses_query_transport(case):
    return any(step.get("operation") == "query" for step in case["steps"])


def connect_transport(options, case):
    if uses_query_transport(case):
        host, port = options.query_endpoint
        return query.Client(
            host,
            port,
            options.user,
            options.password,
            timeout=options.timeout,
            bucket=options.bucket,
        )

    return connect(options, case)


def run_case(case, options):
    validate_case(case)
    if case.get("support") == "unsupported":
        run = CaseRun(case=case, status="UNSUPPORTED")
        run.error = case.get("unsupported_reason", "feature is not implemented")
        return run
    if case.get("applicability") == "internal_only":
        run = CaseRun(case=case, status="NOT_APPLICABLE")
        run.error = case.get("applicability_reason", "concerns internal architecture")
        return run

    client = connect_transport(options, case)
    try:
        run = Executor(client, case, options).run()
    finally:
        client.close()

    run.status = "FAIL" if (run.failures or run.invariants) else "PASS"
    return run


def run_with_reference(case, options):
    target = run_case(case, options)

    if options.reference is None or target.status in (
        "UNSUPPORTED",
        "NOT_APPLICABLE",
        "BLOCKED",
    ):
        return target

    reference_options = argparse.Namespace(**vars(options))
    reference_options.endpoint = options.reference
    reference_options.query_endpoint = parse_query_endpoint(
        os.environ.get("CC_REFERENCE_QUERY"), options.reference
    )
    try:
        reference = run_case(case, reference_options)
    except Blocked as error:
        target.status = "BLOCKED"
        target.error = "reference server unreachable: %s" % error
        return target
    target.reference = reference

    if reference.status != "PASS":
        # The case itself is wrong: a failing reference cannot certify anything about the target.
        target.status = "REFERENCE_FAILURE"
        target.failures.append(
            "reference failed the case: %s" % "; ".join(reference.failures + reference.invariants)
        )
        return target

    differences = comparator.compare(case, reference, target)
    target.differences = differences

    if target.status == "PASS" and differences:
        target.status = "FAIL"
        target.failures.extend(str(difference) for difference in differences)

    return target


def write_reports(results, options, started_at):
    REPORT_DIR.mkdir(parents=True, exist_ok=True)
    failures_dir = REPORT_DIR / "failures"
    failures_dir.mkdir(exist_ok=True)

    counts = {}
    for result in results:
        counts[result.status] = counts.get(result.status, 0) + 1

    payload = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "target": "%s:%s" % options.endpoint,
        "reference": ("%s:%s" % options.reference) if options.reference else None,
        "bucket": options.bucket,
        "server_version": options.server_version,
        "suites": sorted({suite_of(result.case) for result in results}),
        "totals": {
            "cases": len(results),
            "duration_ms": round((time.monotonic() - started_at) * 1000, 1),
            **counts,
        },
        "cases": [result.as_dict() for result in results],
    }

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    json_path = REPORT_DIR / ("conformance-%s.json" % stamp)
    json_path.write_text(json.dumps(payload, indent=2, sort_keys=False), encoding="utf-8")
    (REPORT_DIR / "conformance-latest.json").write_text(
        json.dumps(payload, indent=2, sort_keys=False), encoding="utf-8"
    )

    markdown = render_markdown(payload)
    (REPORT_DIR / ("conformance-%s.md" % stamp)).write_text(markdown, encoding="utf-8")
    (REPORT_DIR / "conformance-latest.md").write_text(markdown, encoding="utf-8")

    for result in results:
        if result.status in ("FAIL", "REFERENCE_FAILURE"):
            artifact = {
                "test_id": result.case.get("id"),
                "seed": None,
                "reference_version": (result.case.get("requirements") or {}).get(
                    "reference_version", "PINNED"
                ),
                "target_commit": os.environ.get("GIT_COMMIT", "PINNED"),
                "sdk_version": "conformance-memcached/1",
                "setup": result.case.get("setup") or {},
                "operations": result.case.get("steps"),
                "expected": [
                    {key: value for key, value in step.items() if key.startswith("expect")}
                    for step in result.case.get("steps", [])
                ],
                "actual": [step.as_dict() for step in result.steps],
                "classification": result.status,
                "failures": result.failures,
                "invariants": result.invariants,
                "differential": [d.as_dict() for d in result.differences],
            }
            path = failures_dir / ("%s.json" % result.case["id"].replace("/", "-"))
            path.write_text(json.dumps(artifact, indent=2), encoding="utf-8")

    return json_path, counts


def render_markdown(payload):
    lines = [
        "# CouchCorner conformance report",
        "",
        "- Generated: %s" % payload["generated_at"],
        "- Target: `%s`" % payload["target"],
        "- Reference: `%s`" % (payload["reference"] or "not configured (target-only run)"),
        "- Server version: `%s`" % payload["server_version"],
        "- Cases: %s" % payload["totals"]["cases"],
        "",
        "| Status | Cases |",
        "| ------ | ----- |",
    ]
    for status in sorted(payload["totals"]):
        if status in ("cases", "duration_ms"):
            continue
        lines.append("| %s | %s |" % (status, payload["totals"][status]))

    lines += ["", "## Cases", "", "| Case | Feature | Status | Detail |", "| ---- | ------- | ------ | ------ |"]
    for case in payload["cases"]:
        detail = ""
        if case["status"] in ("FAIL", "REFERENCE_FAILURE"):
            detail = "; ".join(case.get("failures", [])[:3]).replace("|", "\\|")
        elif case["status"] == "UNSUPPORTED":
            detail = case.get("error", "")
        lines.append(
            "| `%s` | %s | %s | %s |"
            % (case["id"], case.get("feature", ""), case["status"], detail)
        )

    if payload["totals"].get("FAIL") or payload["totals"].get("REFERENCE_FAILURE"):
        lines += ["", "Failure artifacts are written to `reports/failures/`."]

    return "\n".join(lines) + "\n"


def detect_version(options):
    try:
        host, port = options.endpoint
        client = memcached.Client(host, port, timeout=options.timeout)
        try:
            response = client.raw(memcached.OP["version"])
            return response.value.decode("utf-8", "replace") if response.status == 0 else None
        finally:
            client.close()
    except (OSError, memcached.ProtocolError):
        return None


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="run",
        description="Run the CouchCorner compatibility cases against a Couchbase binary protocol server.",
    )
    parser.add_argument("--target", default="127.0.0.1:11210", help="target host:port")
    parser.add_argument(
        "--query-target",
        default=os.environ.get("CC_QUERY_TARGET"),
        help="SQL++ endpoint host:port (defaults to the target host on 8093)",
    )
    parser.add_argument("--reference", default=os.environ.get("CC_REFERENCE"), help="reference host:port")
    parser.add_argument("--user", default=os.environ.get("CC_CONFORMANCE_USER", "application"))
    parser.add_argument(
        "--password", default=os.environ.get("CC_CONFORMANCE_PASSWORD", "hunter2")
    )
    parser.add_argument("--bucket", default=os.environ.get("CC_CONFORMANCE_BUCKET", "default"))
    parser.add_argument("--suite", action="append", default=[], help="limit to a suite (repeatable)")
    parser.add_argument("--id", action="append", default=[], help="limit to case-id fragments")
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--list", action="store_true", help="list cases and exit")
    parser.add_argument("--fail-fast", action="store_true")
    parser.add_argument("--no-report", action="store_true")
    parser.add_argument("--verbose", action="store_true")
    return parser.parse_args(argv)


def main(argv=None):
    options = parse_args(argv or sys.argv[1:])
    options.endpoint = parse_endpoint(options.target)
    options.reference = parse_endpoint(options.reference)
    options.query_endpoint = parse_query_endpoint(options.query_target, options.endpoint)

    suites = set()
    for item in options.suite:
        suites.update(part for part in item.split(",") if part)

    try:
        cases = load_cases(suites or None, options.id or None)
    except CaseError as error:
        print("conformance: %s" % error, file=sys.stderr)
        return 2

    if not cases:
        print("conformance: no cases selected", file=sys.stderr)
        return 2

    if options.list:
        for case in cases:
            print(
                "%-32s %-10s %-24s %s"
                % (case["id"], suite_of(case), case.get("feature", ""), case.get("priority", ""))
            )
        return 0

    options.server_version = detect_version(options)
    started_at = time.monotonic()
    results = []

    for case in cases:
        try:
            result = run_with_reference(case, options)
        except Blocked as error:
            result = CaseRun(case=case, status="BLOCKED", error=str(error))
            results.append(result)
            print("BLOCKED %s: %s" % (case["id"], error), file=sys.stderr)
            if options.fail_fast:
                break
            continue
        except CaseError as error:
            result = CaseRun(case=case, status="FAIL", error=str(error), failures=[str(error)])

        results.append(result)

        print(
            "%-8s %-34s %s"
            % (result.status, case["id"], ("%6.1fms" % result.duration_ms) if result.duration_ms else "")
        )
        if options.verbose or result.status in ("FAIL", "REFERENCE_FAILURE"):
            for failure in result.failures[:20]:
                print("         %s" % failure)
            for problem in result.invariants:
                print("         invariant: %s" % problem)

        if options.fail_fast and result.status in ("FAIL", "REFERENCE_FAILURE"):
            break

    if not options.no_report:
        path, counts = write_reports(results, options, started_at)
        print("\nreport: %s" % path)
        print("totals: " + ", ".join("%s=%d" % item for item in sorted(counts.items())))

    failed = [r for r in results if r.status in ("FAIL", "REFERENCE_FAILURE")]
    blocked = [r for r in results if r.status == "BLOCKED"]

    if blocked and not failed:
        return 2
    return 1 if failed else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception:  # noqa: BLE001 - the runner must report, not traceback silently
        traceback.print_exc()
        sys.exit(2)
