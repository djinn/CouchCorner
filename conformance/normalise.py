# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Normalisation rules for the differential comparator (SPECS section 30).

The comparator compares what a client can observe, not how a server produced it. Two rules are
essential and easy to get wrong:

* CAS tokens are opaque. Their absolute values differ between servers and between runs, so they
  are replaced by tokens assigned in order of first appearance per run. Equality relationships
  survive: two observations that shared a CAS still share a token.
* Diagnostics are server-specific. Error statuses are compared exactly; error text is not,
  because both Couchbase and CouchCorner are entitled to phrase a message differently.

Nothing else is normalised. In particular numeric values, document contents, ordering and
presence are compared as they were observed (SPECS 30.3).
"""

import base64
import binascii
import json

_RAW = "__raw__"


def cas_tokens(observations):
    """Map each distinct CAS in a run to a token, in order of first appearance."""
    tokens = {}
    for observation in observations:
        cas = observation.get("cas")
        if cas in (None, 0):
            continue
        if cas not in tokens:
            tokens[cas] = "cas#%d" % len(tokens)
    return tokens


def observation(record, tokens):
    """Return the comparable projection of one step record."""
    return {
        "operation": record.get("operation"),
        "status": record.get("status"),
        "flags": record.get("flags"),
        "datatype": record.get("datatype"),
        "key": record.get("key"),
        "value": record.get("value"),
        "cas": tokens.get(record.get("cas"), None) if record.get("cas") else None,
    }


def decode_value(raw):
    """Represent a document body so that JSON equality and byte equality are distinguishable.

    A JSON body decodes to a Python value. Anything else is a base64 string under a marker key,
    so a comparator can never mistake a JSON string for raw bytes with the same characters.
    """
    if raw is None:
        return None
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return {_RAW: base64.b64encode(raw).decode()}
    try:
        value = json.loads(text)
    except json.JSONDecodeError:
        return {_RAW: base64.b64encode(raw).decode()}
    # A JSON number or string is a legitimate document body, so wrap non-container values to
    # keep them distinguishable from the raw marker. Containers cannot collide with the marker.
    if isinstance(value, (dict, list)):
        return value
    return {"__json__": value}


def encode_value(value):
    """Turn a YAML/JSON case value into the bytes and datatype an SDK would send."""
    if isinstance(value, (dict, list)):
        return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode(), 1
    if isinstance(value, (int, float, bool)) or value is None:
        return json.dumps(value, separators=(",", ":")).encode(), 1
    if isinstance(value, str):
        return value.encode(), 0
    raise TypeError("cannot encode %r as a document" % (value,))


def b64decode(value):
    try:
        return base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError) as error:
        raise ValueError("invalid base64 value: %s" % error)


def multiset(values):
    """A comparable multiset that keeps duplicates (SPECS 30.2)."""
    return sorted(values, key=lambda item: json.dumps(item, sort_keys=True, default=str))
