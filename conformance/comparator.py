# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Differential comparator (SPECS section 30).

The suite runs the same operation sequence against a reference server and against the target,
then compares the observations. A case that fails against the reference is a REFERENCE_FAILURE,
not a target failure: the case itself is wrong, and reporting it as a compatibility defect would
be dishonest.
"""

import normalise


class Difference:
    def __init__(self, step, field, reference, target, rule):
        self.step = step
        self.field = field
        self.reference = reference
        self.target = target
        self.rule = rule

    def as_dict(self):
        return {
            "step": self.step,
            "field": self.field,
            "reference": self.reference,
            "target": self.target,
            "rule": self.rule,
        }

    def __str__(self):
        return "step %s: %s differs (reference %r, target %r, %s)" % (
            self.step,
            self.field,
            self.reference,
            self.target,
            self.rule,
        )


def compare(case, reference_run, target_run):
    """Compare two runs of the same case. Both runs are `runner.CaseRun` objects."""
    differences = []

    reference_steps = reference_run.records
    target_steps = target_run.records

    if len(reference_steps) != len(target_steps):
        differences.append(
            Difference(
                "-",
                "number_of_steps",
                len(reference_steps),
                len(target_steps),
                "exact",
            )
        )
        return differences

    reference_tokens = normalise.cas_tokens(reference_steps)
    target_tokens = normalise.cas_tokens(target_steps)

    for index, (reference, target) in enumerate(zip(reference_steps, target_steps)):
        left = normalise.observation(reference, reference_tokens)
        right = normalise.observation(target, target_tokens)

        for field in ("operation", "status", "flags", "datatype", "key", "value", "cas"):
            if left[field] != right[field]:
                differences.append(
                    Difference(
                        index,
                        field,
                        left[field],
                        right[field],
                        "cas_token" if field == "cas" else "exact",
                    )
                )

    return differences
