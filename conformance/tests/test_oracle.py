"""Self-tests for the conformance oracle.

The comparator and the normalisation rules decide whether a compatibility claim is true. They
must be tested themselves, or a bug in the oracle silently converts a target failure into a
pass. These tests do not need a server.
"""

import base64
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import comparator  # noqa: E402
import memcached  # noqa: E402
import normalise  # noqa: E402
import runner  # noqa: E402


def observation(operation="get", status="SUCCESS", value=None, cas=None, flags=None):
    return {
        "operation": operation,
        "status": status,
        "code": 0 if status == "SUCCESS" else 1,
        "flags": flags,
        "datatype": None,
        "key": None,
        "value": value,
        "cas": cas,
    }


class CaseRun:
    def __init__(self, records):
        self.records = records


class EncodingTest(unittest.TestCase):
    def test_json_containers_are_sent_as_json(self):
        raw, datatype = normalise.encode_value({"a": [1, 2]})
        self.assertEqual(raw, b'{"a":[1,2]}')
        self.assertEqual(datatype, 1)

    def test_raw_datatype_sends_bytes(self):
        value, datatype = runner.document_value({"value": "plain", "datatype": "raw"})
        self.assertEqual(value, b"plain")
        self.assertEqual(datatype, 0)

    def test_base64_values_are_decoded_exactly(self):
        value, _ = runner.document_value({"value_b64": "AAECAwQ="})
        self.assertEqual(value, b"\x00\x01\x02\x03\x04")

    def test_decode_distinguishes_json_container_from_raw_bytes(self):
        self.assertEqual(normalise.decode_value(b'{"a":1}'), {"a": 1})
        self.assertEqual(normalise.decode_value(b"\x00\xff"), {"__raw__": "AP8="})
        self.assertEqual(normalise.decode_value(b"5"), {"__json__": 5})

    def test_uleb128_matches_the_collections_encoding(self):
        self.assertEqual(memcached.uleb128(0), b"\x00")
        self.assertEqual(memcached.uleb128(127), b"\x7f")
        self.assertEqual(memcached.uleb128(128), b"\x80\x01")
        self.assertEqual(memcached.uleb128(300), b"\xac\x02")


class CasNormalisationTest(unittest.TestCase):
    def test_absolute_values_are_replaced_but_equality_survives(self):
        left_observations = [observation(cas=111), observation(cas=111), observation(cas=222)]
        right_observations = [observation(cas=900), observation(cas=900), observation(cas=5)]

        left = normalise.cas_tokens(left_observations)
        right = normalise.cas_tokens(right_observations)

        self.assertEqual(
            [normalise.observation(item, left)["cas"] for item in left_observations],
            [normalise.observation(item, right)["cas"] for item in right_observations],
        )

    def test_two_tokens_are_not_merged(self):
        tokens = normalise.cas_tokens([observation(cas=1), observation(cas=2)])
        self.assertNotEqual(tokens[1], tokens[2])

    def test_zero_and_missing_cas_are_not_tokens(self):
        self.assertEqual(normalise.cas_tokens([observation(cas=0), observation(cas=None)]), {})


class ComparatorTest(unittest.TestCase):
    def test_identical_runs_with_different_cas_values_match(self):
        left = CaseRun([observation(cas=10), observation(cas=11)])
        right = CaseRun([observation(cas=5000), observation(cas=5001)])
        self.assertEqual(comparator.compare({}, left, right), [])

    def test_changed_document_is_a_difference(self):
        left = CaseRun([observation(value={"n": 1})])
        right = CaseRun([observation(value={"n": 2})])
        differences = comparator.compare({}, left, right)
        self.assertEqual([d.field for d in differences], ["value"])

    def test_changed_cas_relationship_is_a_difference(self):
        # Both views use two CAS values, but the reference wrote twice while the target reused
        # one token. Normalising absolute values must not hide that.
        left = CaseRun([observation(cas=1), observation(cas=2)])
        right = CaseRun([observation(cas=7), observation(cas=7)])
        differences = comparator.compare({}, left, right)
        self.assertEqual([d.field for d in differences], ["cas"])
        self.assertEqual(differences[0].rule, "cas_token")

    def test_status_and_ordering_are_exact(self):
        left = CaseRun([observation(status="KEY_ENOENT")])
        right = CaseRun([observation(status="SUCCESS")])
        self.assertEqual([d.field for d in comparator.compare({}, left, right)], ["status"])

    def test_different_number_of_observations_is_a_difference(self):
        differences = comparator.compare({}, CaseRun([observation()]), CaseRun([]))
        self.assertEqual(differences[0].field, "number_of_steps")


class InvariantTest(unittest.TestCase):
    def before(self, cas=1, raw=b"a", flags=0):
        return {"status": "SUCCESS", "cas": cas, "raw": raw, "flags": flags}

    def after_missing(self):
        return {"status": "KEY_ENOENT", "cas": None, "raw": None, "flags": None}

    def test_success_without_cas_change_is_reported(self):
        tracker = runner.InvariantTracker(["successful_mutation_changes_cas"])
        result = runner.StepResult(index=0, operation="replace", status="SUCCESS", ok=True, cas=1)
        tracker.observe({"operation": "replace", "key": "k"}, result, self.before(cas=1), self.before(cas=1))
        self.assertTrue(tracker.problems)

    def test_failed_mutation_that_changed_the_document_is_reported(self):
        tracker = runner.InvariantTracker(["failed_mutation_does_not_change_document"])
        result = runner.StepResult(index=0, operation="replace", status="KEY_EEXISTS", ok=False)
        tracker.observe({"operation": "replace", "key": "k"}, result, self.before(), self.before(cas=2))
        self.assertTrue(tracker.problems)

    def test_failed_mutation_that_created_a_document_is_reported(self):
        tracker = runner.InvariantTracker(["failed_mutation_does_not_change_document"])
        result = runner.StepResult(index=0, operation="insert", status="KEY_EEXISTS", ok=False)
        tracker.observe({"operation": "insert", "key": "k"}, result, self.after_missing(), self.before())
        self.assertTrue(tracker.problems)

    def test_repeated_cas_is_reported(self):
        tracker = runner.InvariantTracker(["cas_values_are_unique"])
        first = runner.StepResult(index=0, operation="upsert", status="SUCCESS", ok=True, cas=9)
        second = runner.StepResult(index=1, operation="append", status="SUCCESS", ok=True, cas=9)
        tracker.observe({"operation": "upsert", "key": "k"}, first, None, None)
        tracker.observe({"operation": "append", "key": "k"}, second, None, None)
        self.assertTrue(tracker.problems)

    def test_a_clean_sequence_is_silent(self):
        tracker = runner.InvariantTracker(list(runner.INVARIANTS))
        first = runner.StepResult(index=0, operation="upsert", status="SUCCESS", ok=True, cas=1)
        second = runner.StepResult(index=1, operation="replace", status="SUCCESS", ok=True, cas=2)
        tracker.observe({"operation": "upsert", "key": "k"}, first, None, None)
        tracker.observe(
            {"operation": "replace", "key": "k"},
            second,
            self.before(cas=1),
            self.before(cas=2),
        )
        self.assertEqual(tracker.problems, [])


class SubstitutionTest(unittest.TestCase):
    def test_whole_value_substitution_keeps_the_type(self):
        executor = runner.Executor(None, {"steps": []}, runner.parse_args([]))
        executor.vars["cas"] = 1234567890123
        self.assertEqual(executor.substitute("${cas}"), 1234567890123)

    def test_interpolation_is_stringified(self):
        executor = runner.Executor(None, {"steps": []}, runner.parse_args([]))
        executor.vars["key"] = "doc"
        self.assertEqual(executor.substitute("${key}-suffix"), "doc-suffix")

    def test_unknown_variable_is_an_error(self):
        executor = runner.Executor(None, {"steps": []}, runner.parse_args([]))
        with self.assertRaises(KeyError):
            executor.substitute("${missing}")


class CorpusTest(unittest.TestCase):
    def test_every_case_is_structurally_valid(self):
        cases = runner.load_cases()
        self.assertGreater(len(cases), 10)
        for case in cases:
            runner.validate_case(case)

    def test_case_ids_are_unique(self):
        ids = [case["id"] for case in runner.load_cases()]
        self.assertEqual(len(ids), len(set(ids)))

    def test_expected_errors_are_known_statuses_or_aliases(self):
        known = set(memcached.STATUS.values()) | set(memcached.ALIASES)
        for case in runner.load_cases():
            for step in case.get("steps") or []:
                if "expect_error" in step:
                    self.assertIn(step["expect_error"], known, case["id"])
                if "expect_status" in step and isinstance(step["expect_status"], str):
                    self.assertIn(step["expect_status"], known, case["id"])

    def test_every_case_records_provenance(self):
        for case in runner.load_cases():
            provenance = case.get("provenance") or {}
            self.assertIn(provenance.get("type"), {"independently_authored", "adapted", "observed"})
            self.assertTrue(provenance.get("license"), case["id"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
