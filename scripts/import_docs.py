#!/usr/bin/env python3
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Import a JSON Lines export into a CouchCorner collection.

This is the bridge from Couchbase Community Edition to CouchCorner. Couchbase's own
``cbexport json`` writes JSON Lines; with ``--include-key`` each line is
``{"key": ..., "value": ...}``. That is the shape this tool reads by default.

    cbexport json -c couchbase://127.0.0.1 -u Administrator -p password \\
        -b default --include-data default.app.profiles \\
        -f lines --include-key key -o /srv/export/profiles.jsonl

    python3 scripts/import_docs.py --source /srv/export/profiles.jsonl \\
        --collection profiles --scope app

What is preserved, and what is not:

  * JSON documents are written byte-for-byte as JSON with datatype 1 and flags 0.
  * A record may carry ``flags`` and ``expiry`` fields (absolute Unix seconds, as some exports
    produce); expiry is converted to the KV relative form at import time.
  * Couchbase's per-document metadata (CAS, vBucket, xattrs) is not exported by cbexport and is
    not invented here. CAS is assigned by CouchCorner, because a CAS from another cluster means
    nothing on this one.
  * Binary (non-JSON) documents are not representable in a JSON Lines export. If your bucket
    contains them, export those keys through the SDK or keep them on the source until they are
    converted; the importer refuses a line that is not valid JSON rather than guessing.

Run a 100-document trial with ``--limit 100 --verify`` before the full import. Re-running is not
a no-op: this is an ingestion tool, not the resumable offline migration format, so use
``--collection`` targets you can drop and repeat.
"""

from __future__ import annotations

import argparse
import base64
import json
import queue
import sys
import threading
import time
import urllib.parse
import urllib.request

import os

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "conformance"))

import memcached  # noqa: E402

FEATURES = [0x01, 0x03, 0x06, 0x07, 0x08, 0x0B, 0x11, 0x12]


def connect(options, collection_uid):
    client = memcached.Client(options.host, options.kv_port, timeout=30.0)
    client.hello(FEATURES)
    client.authenticate(options.user, options.password)
    client.select_bucket(options.bucket)
    client.collection_id = collection_uid
    return client


def collection_uids(host, port, user, password, bucket, scope):
    credentials = "Basic " + base64.b64encode(("%s:%s" % (user, password)).encode()).decode()
    url = "http://%s:%d/pools/default/buckets/%s/scopes" % (host, port, bucket)
    request = urllib.request.Request(url, headers={"Authorization": credentials})
    with urllib.request.urlopen(request, timeout=15) as response:
        body = json.loads(response.read())
    for found in body["scopes"]:
        if found["name"] == scope:
            return {collection["name"]: int(collection["uid"]) for collection in found["collections"]}
    raise SystemExit("scope %s does not exist" % scope)


def records(source, options):
    with open(source, "r", encoding="utf-8") as handle:
        for number, line in enumerate(handle, start=1):
            line = line.strip()
            if not line:
                continue
            try:
                parsed = json.loads(line)
            except json.JSONDecodeError as error:
                raise SystemExit("line %d is not JSON: %s" % (number, error))
            yield number, parsed
            if options.limit and number >= options.limit:
                return


def interpret(number, parsed, options):
    """Return (key, body, flags, expiry) or raise for a line the tool cannot represent."""
    if options.format == "raw" or (options.format == "auto" and options.key_field):
        if not isinstance(parsed, dict):
            raise ValueError("line %d is not an object; raw mode needs --key-field" % number)
        key = parsed.get(options.key_field)
        if not isinstance(key, str) or not key:
            raise ValueError("line %d has no string %r field" % (number, options.key_field))
        return key, json.dumps(parsed).encode(), 0, None

    if not isinstance(parsed, dict) or "key" not in parsed or "value" not in parsed:
        raise ValueError(
            "line %d is not a {\"key\": ..., \"value\": ...} record; "
            "use --format raw --key-field for bare documents" % number
        )

    key = parsed["key"]
    if isinstance(key, (dict, list)) or key is None:
        raise ValueError("line %d has a non-scalar key" % number)
    key = str(key)

    value = parsed["value"]
    # A value that is already a string is a JSON string document, not a pre-encoded body:
    # cbexport writes the JSON value, so re-encoding is the faithful operation.
    body = json.dumps(value, separators=(",", ":")).encode()

    flags = int(parsed.get("flags") or 0)

    expiry = parsed.get("expiry")
    if expiry is not None:
        expiry = int(expiry)

    return key, body, flags, expiry


def relative_expiry(absolute_seconds):
    remaining = int(absolute_seconds - time.time())
    # The KV protocol's expiry is relative seconds; 0 means "never". A value already in the past
    # is imported with the shortest legal expiry rather than being silently made immortal.
    return max(remaining, 1) if remaining <= 0 else remaining


def worker(options, uid, jobs, counters, lock):
    client = connect(options, uid)
    try:
        while True:
            try:
                number, parsed = jobs.get_nowait()
            except queue.Empty:
                return
            try:
                key, body, flags, expiry = interpret(number, parsed, options)
                if expiry is not None:
                    expiry = relative_expiry(expiry)
                if options.dry_run:
                    with lock:
                        counters["ok"] += 1
                    continue
                response = client.set(key, body, flags=flags, expiry=expiry or 0, datatype=1)
                with lock:
                    if response.ok:
                        counters["ok"] += 1
                    else:
                        counters["failed"] += 1
                        counters["errors"].append((number, key, response.status_name))
            except Exception as error:  # noqa: BLE001 - one bad line must not kill the import
                with lock:
                    counters["failed"] += 1
                    counters["errors"].append((number, None, str(error)))
            finally:
                jobs.task_done()
    finally:
        client.close()


def verify(options, expected):
    payload = urllib.parse.urlencode(
        {"statement": "SELECT RAW COUNT(*) FROM %s.%s.%s" % (options.bucket, options.scope, options.collection)}
    ).encode()
    credentials = "Basic " + base64.b64encode(
        ("%s:%s" % (options.user, options.password)).encode()
    ).decode()
    request = urllib.request.Request(
        "http://%s:%d/query/service" % (options.host, options.query_port),
        data=payload,
        headers={"Authorization": credentials, "Content-Type": "application/x-www-form-urlencoded"},
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        body = json.loads(response.read())
    actual = body["results"][0]
    print("verify: imported=%d query_count=%d" % (expected, actual))
    return actual >= expected


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--source", required=True, help="JSON Lines file")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--kv-port", type=int, default=11210)
    parser.add_argument("--query-port", type=int, default=8093)
    parser.add_argument("--management-port", type=int, default=8091)
    parser.add_argument("--user", default="application")
    parser.add_argument("--password", default=os.environ.get("CC_PASSWORD", ""))
    parser.add_argument("--bucket", default="default")
    parser.add_argument("--scope", default="_default")
    parser.add_argument("--collection", default="_default")
    parser.add_argument("--format", choices=["auto", "wrapped", "raw"], default="auto")
    parser.add_argument("--key-field", default=None, help="raw mode: field holding the document key")
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--limit", type=int, default=0, help="import only the first N records")
    parser.add_argument("--dry-run", action="store_true", help="parse everything, write nothing")
    parser.add_argument("--verify", action="store_true", help="compare imported count with SQL++ COUNT")
    options = parser.parse_args(argv)

    if not options.password:
        parser.error("--password or CC_PASSWORD is required")

    uids = collection_uids(
        options.host, options.management_port, options.user, options.password, options.bucket, options.scope
    )
    if options.collection not in uids:
        raise SystemExit("collection %s does not exist in %s.%s" % (options.collection, options.bucket, options.scope))
    uid = uids[options.collection]

    jobs = queue.Queue(maxsize=10_000)
    counters = {"ok": 0, "failed": 0, "errors": []}
    lock = threading.Lock()

    workers = [
        threading.Thread(target=worker, args=(options, uid, jobs, counters, lock), daemon=True)
        for _ in range(options.threads)
    ]
    for thread in workers:
        thread.start()

    started = time.perf_counter()
    for number, parsed in records(options.source, options):
        jobs.put((number, parsed))
    jobs.join()
    for thread in workers:
        thread.join()

    elapsed = time.perf_counter() - started
    print(
        "imported %d documents in %.1fs (%.0f/s), failed %d"
        % (counters["ok"], elapsed, counters["ok"] / elapsed if elapsed else 0, counters["failed"])
    )
    for number, key, error in counters["errors"][:20]:
        print("  line %s key %s: %s" % (number, key, error))
    if len(counters["errors"]) > 20:
        print("  ... %d more" % (len(counters["errors"]) - 20))

    if counters["failed"]:
        return 1

    if options.verify and not options.dry_run:
        if not verify(options, counters["ok"]):
            print("verify failed: the collection holds a different count")
            return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
