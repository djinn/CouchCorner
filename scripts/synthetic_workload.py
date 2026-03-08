#!/usr/bin/env python3
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""A synthetic application workload against a running CouchCorner server.

This is not a conformance case. It exists to answer a different question: when a
normal application-shaped mix of operations arrives from several clients at
once, does the server stay correct and does it stay up?

The shape is deliberately ordinary:

  profiles   JSON documents with nested objects, arrays, missing fields and
             explicit nulls, loaded concurrently
  mixed      reads, compare-and-swap read-modify-write, counters and partial
             (subdocument) updates against those profiles
  sessions   short-TTL documents that must become invisible, not merely stale
  query      SQL++ aggregations, parameters and an index that is created
             while the workload is running

Every phase checks an invariant, because throughput alone proves nothing. The
script exits non-zero if any invariant fails.

Usage:

    DATABASE_URL=... CC_ALLOW_PLAINTEXT=1 mix run scripts/query_server.exs &
    python3 scripts/synthetic_workload.py [--profiles 2000] [--threads 8]

Only the standard library is used; the protocol client is the one in
``conformance/``, which is written independently of the server.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import random
import statistics
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "conformance"))

import memcached  # noqa: E402
import query as query_client  # noqa: E402

FEATURES = [0x01, 0x03, 0x06, 0x07, 0x08, 0x0B, 0x11, 0x12]

CITIES = ["Melbourne", "Sydney", "Brisbane", "Perth", "Hobart", "Adelaide"]
TAGS = ["coffee", "cycling", "music", "hiking", "reading", "gaming"]
SCOPE = "app"
COLLECTIONS = ["profiles", "sessions", "events", "counters"]


# ---------------------------------------------------------------------------
# management helpers
# ---------------------------------------------------------------------------


class Admin:
    def __init__(self, host, port, user, password):
        self.base = "http://%s:%d" % (host, port)
        self.credentials = base64.b64encode(("%s:%s" % (user, password)).encode()).decode()

    def request(self, method, path, form=None):
        body = urllib.parse.urlencode(form).encode() if form else b""
        request = urllib.request.Request(
            self.base + path,
            data=body if method != "GET" else None,
            headers={
                "Authorization": "Basic " + self.credentials,
                "Content-Type": "application/x-www-form-urlencoded",
            },
            method=method,
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, json.loads(response.read() or b"{}")
        except urllib.error.HTTPError as error:
            raw = error.read()
            return error.code, json.loads(raw) if raw else {}

    def ensure_scope(self, bucket, scope):
        status, _ = self.request("POST", "/pools/default/buckets/%s/scopes" % bucket, {"name": scope})
        assert status in (200, 409), "could not create scope: %s" % status

    def ensure_collection(self, bucket, scope, collection):
        status, _ = self.request(
            "POST", "/pools/default/buckets/%s/scopes/%s/collections" % (bucket, scope), {"name": collection}
        )
        assert status in (200, 409), "could not create collection %s: %s" % (collection, status)

    def scope_uids(self, bucket, scope):
        status, body = self.request("GET", "/pools/default/buckets/%s/scopes" % bucket)
        assert status == 200, "scopes endpoint returned %s" % status
        found = [s for s in body["scopes"] if s["name"] == scope]
        assert found, "scope %s not in manifest" % scope
        return {c["name"]: int(c["uid"]) for c in found[0]["collections"]}


# ---------------------------------------------------------------------------
# client helpers
# ---------------------------------------------------------------------------


def connect(host, port, user, password, bucket, collection_uid):
    client = memcached.Client(host, port, timeout=15.0)
    client.hello(FEATURES)
    client.authenticate(user, password)
    client.select_bucket(bucket)
    client.collection_id = collection_uid
    return client


def percentile(values, fraction):
    if not values:
        return 0.0
    ordered = sorted(values)
    index = min(len(ordered) - 1, int(round(fraction * (len(ordered) - 1))))
    return ordered[index]


class Metrics:
    def __init__(self):
        self.lock = threading.Lock()
        self.latencies = {}
        self.errors = {}
        self.expected = {}

    def record(self, operation, seconds, error=None):
        with self.lock:
            self.latencies.setdefault(operation, []).append(seconds)
            if error:
                self.errors[error] = self.errors.get(error, 0) + 1

    def expect(self, status):
        """A status the workload asked for and does not count as a failure.

        The append-only event log is created with ADD by every worker; exactly one wins and the
        rest are told the key exists. Reporting those as errors would hide real ones.
        """
        with self.lock:
            self.expected[status] = self.expected.get(status, 0) + 1

    def report(self):
        rows = []
        for operation, samples in sorted(self.latencies.items()):
            rows.append(
                {
                    "operation": operation,
                    "count": len(samples),
                    "p50_ms": round(percentile(samples, 0.50) * 1000, 2),
                    "p95_ms": round(percentile(samples, 0.95) * 1000, 2),
                    "p99_ms": round(percentile(samples, 0.99) * 1000, 2),
                }
            )
        return rows


def timed(metrics, operation, function, *args, expected_status=(), **kwargs):
    started = time.perf_counter()
    try:
        result = function(*args, **kwargs)
    except Exception as error:  # noqa: BLE001 - a workload records, it does not recover
        metrics.record(operation, time.perf_counter() - started, error=type(error).__name__)
        raise
    elapsed = time.perf_counter() - started
    metrics.record(operation, elapsed)
    if not result.ok:
        if result.status_name in expected_status:
            metrics.expect(result.status_name)
        else:
            metrics.record(operation, 0, error="%s:%s" % (operation, result.status_name))
    return result


def run_threads(count, body):
    threads = [threading.Thread(target=body, args=(index,)) for index in range(count)]
    started = time.perf_counter()
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    return time.perf_counter() - started


# ---------------------------------------------------------------------------
# phases
# ---------------------------------------------------------------------------


def make_profile(index):
    city = random.choice(CITIES)
    profile = {
        "name": "user-%05d" % index,
        "email": "user-%05d@example.test" % index,
        "city": city,
        "age": random.randint(18, 75),
        "tags": random.sample(TAGS, random.randint(0, 3)),
        "preferences": {"theme": random.choice(["dark", "light"]), "alerts": random.random() < 0.5},
        "balance": round(random.uniform(0, 5000), 2),
        "created_at": "2026-01-01T00:00:00Z",
    }
    # Real corpora have holes and explicit nulls; both must survive a round trip.
    if index % 7 == 0:
        profile["age"] = None
    if index % 11 == 0:
        profile["nickname"] = None
    if index % 13 == 0:
        del profile["tags"]
    return profile


def phase_load(host, port, user, password, bucket, uid, profiles, threads, metrics, profiles_written):
    def worker(worker_index):
        random.seed(1000 + worker_index)
        client = connect(host, port, user, password, bucket, uid)
        try:
            for index in range(worker_index, profiles, threads):
                body = json.dumps(make_profile(index)).encode()
                response = timed(metrics, "set", client.set, "profile::%06d" % index, body, datatype=1)
                if not response.ok:
                    raise RuntimeError("set failed: %s" % response.status_name)
                profiles_written.add(index)
        finally:
            client.close()

    return run_threads(threads, worker)


def phase_mixed(host, port, user, password, bucket, profile_uid, event_uid, counter_uid, profiles, threads, metrics, expected_visits):
    lock = threading.Lock()

    def worker(worker_index):
        random.seed(2000 + worker_index)
        client = connect(host, port, user, password, bucket, profile_uid)
        increments = 0
        try:
            for _ in range(max(50, profiles // threads)):
                key = "profile::%06d" % random.randrange(profiles)
                roll = random.random()
                if roll < 0.65:
                    timed(metrics, "get", client.get, key)
                elif roll < 0.85:
                    # Optimistic read-modify-write. A lost CAS is retried; a lost update is not.
                    for _attempt in range(5):
                        current = timed(metrics, "get_for_cas", client.get, key)
                        if not current.ok:
                            break
                        document = current.json()
                        document["last_login"] = "2026-02-01T12:00:00Z"
                        document["visits"] = document.get("visits", 0) + 1
                        updated = timed(
                            metrics,
                            "cas_replace",
                            client.replace,
                            key,
                            json.dumps(document).encode(),
                            current.cas,
                            datatype=1,
                            # The wire calls a lost CAS KEY_EEXISTS; SQL++ calls the same thing
                            # CAS_MISMATCH. Both mean "retry with the newer document".
                            expected_status=("KEY_EEXISTS", "CAS_MISMATCH"),
                        )
                        if updated.ok:
                            increments += 1
                            with lock:
                                expected_visits[key] = expected_visits.get(key, 0) + 1
                            break
                        if updated.status_name not in ("KEY_EEXISTS", "CAS_MISMATCH"):
                            break
                elif roll < 0.95:
                    # Counters are binary documents (eight bytes, datatype 0). They live in
                    # their own collection so that a query over profiles is a query over
                    # profiles, not over profiles plus whatever the application counts.
                    city = random.choice(CITIES)
                    counter_uid_switch(client, counter_uid)
                    timed(metrics, "counter", client.counter, "pageviews::" + city, 1, 0)
                    counter_uid_switch(client, profile_uid)
                else:
                    # About one profile in thirteen has no `tags` array. That is a legitimate
                    # SUBDOC_PATH_NOT_FOUND, not a server failure, and it must not be retried:
                    # the workload asserts the error category and moves on.
                    timed(
                        metrics,
                        "subdoc_array_push",
                        client.subdoc,
                        "subdoc_array_push_last",
                        key,
                        "tags",
                        b'"recent"',
                        expected_status=("SUBDOC_PATH_NOT_FOUND",),
                    )

            client.collection_id = event_uid
            timed(metrics, "event_add", client.add, "event::000001", b'{"type": "login"}\n', expected_status=("KEY_EEXISTS",))
            timed(metrics, "event_append", client.append, "event::000001", b'{"type": "login"}\n')
        finally:
            client.collection_id = profile_uid
            client.close()

    return run_threads(threads, worker)


def counter_uid_switch(client, uid):
    client.collection_id = uid


def phase_sessions(host, port, user, password, bucket, session_uid, count, metrics):
    client = connect(host, port, user, password, bucket, session_uid)
    try:
        for index in range(count):
            body = json.dumps({"user": "user-%05d" % index, "token": "t%d" % index}).encode()
            response = timed(metrics, "session_set", client.set, "session::%06d" % index, body, expiry=2, datatype=1)
            if not response.ok:
                raise RuntimeError("session set failed: %s" % response.status_name)

        visible = sum(1 for index in range(count) if client.get("session::%06d" % index).ok)
        time.sleep(3.2)
        remaining = sum(1 for index in range(count) if client.get("session::%06d" % index).ok)
    finally:
        client.close()
    return visible, remaining


def phase_query(host, port, user, password, bucket, metrics, results):
    client = query_client.Client(host, port, user, password)
    # A three-part keyspace is unambiguous: bucket.scope.collection. A single name would be read
    # as a bucket, which is why the source is spelled out here rather than relying on a context.
    source = "%s.%s.profiles" % (bucket, SCOPE)

    def execute(statement, args=None, name="query"):
        started = time.perf_counter()
        status, body = client.execute(statement, args=args)
        metrics.record(name, time.perf_counter() - started)
        if status != 200:
            raise RuntimeError("%s failed: %s %s" % (statement[:60], status, json.dumps(body)[:300]))
        return body["results"]

    def one(statement, args=None):
        rows = execute(statement, args)
        return rows[0] if rows else None

    results["count"] = one("SELECT RAW COUNT(*) FROM " + source)
    results["null_age"] = one("SELECT RAW COUNT(*) FROM " + source + " WHERE age IS NULL")
    results["missing_tags"] = one("SELECT RAW COUNT(*) FROM " + source + " WHERE tags IS MISSING")
    results["by_city"] = execute(
        "SELECT city, COUNT(*) AS n, AVG(age) AS avg_age FROM "
        + source
        + " WHERE age IS NOT NULL GROUP BY city ORDER BY n DESC"
    )
    counters = "%s.%s.counters" % (bucket, SCOPE)
    results["counter_documents"] = one("SELECT RAW COUNT(*) FROM " + counters)
    results["top_tags"] = execute(
        "SELECT RAW COUNT(*) FROM " + source + " UNNEST tags AS t WHERE t = $1",
        ["coffee"],
    )
    results["injection"] = execute(
        "SELECT RAW name FROM " + source + " WHERE email = $1",
        ["x' OR 1=1; DROP TABLE documents; --"],
    )

    before = execute(
        "SELECT RAW name FROM " + source + " WHERE city = $1 AND age > 40 ORDER BY name",
        ["Melbourne"],
    )
    # The index may already exist from an earlier run; 12017 is the answer a provisioning
    # script has to treat as "already done", not as a failure.
    started = time.perf_counter()
    status, body = client.execute("CREATE INDEX synthetic_by_city_age ON " + source + " (city, age)")
    metrics.record("create_index", time.perf_counter() - started)
    if status not in (200, 409):
        raise RuntimeError("CREATE INDEX failed: %s %s" % (status, json.dumps(body)[:300]))
    after = execute(
        "SELECT RAW name FROM " + source + " WHERE city = $1 AND age > 40 ORDER BY name",
        ["Melbourne"],
    )
    plan = execute("EXPLAIN SELECT RAW name FROM " + source + " WHERE city = $1 AND age > 40", ["Melbourne"])
    results["index"] = {
        "same_answer": before == after,
        "rows": len(before),
        "plan_mentions_index": "Index Cond" in json.dumps(plan) or "Bitmap Index Scan" in json.dumps(plan),
    }
    results["index_plan"] = json.dumps(plan)[:600]


def phase_verify(host, port, user, password, bucket, profile_uid, counter_uid, expected_visits, results):
    client = connect(host, port, user, password, bucket, profile_uid)
    mismatches = []
    counters = {}
    try:
        for key, expected in list(expected_visits.items())[:200]:
            response = client.get(key)
            if not response.ok:
                mismatches.append((key, "missing"))
                continue
            actual = response.json().get("visits")
            if actual != expected:
                mismatches.append((key, "visits %s != %s" % (actual, expected)))

        client.collection_id = counter_uid
        for city in CITIES:
            response = client.get("pageviews::" + city)
            counters[city] = response.counter() if response.ok else 0
    finally:
        client.close()

    results["cas_mismatches"] = mismatches
    results["counters"] = counters
    results["document_count"] = results.get("count")


def phase_management(host, port, user, password, bucket, admin, results):
    status, pools = admin.request("GET", "/pools")
    assert status == 200, "pools returned %s" % status
    status, config = admin.request("GET", "/pools/default/buckets/%s" % bucket)
    assert status == 200, "bucket config returned %s" % status
    status, scopes = admin.request("GET", "/pools/default/buckets/%s/scopes" % bucket)
    assert status == 200, "scopes returned %s" % status
    results["management"] = {
        "pool_uuid": bool(pools.get("uuid")),
        "kv_port": [n["services"]["kv"] for n in config["nodesExt"]],
        "collections": sorted(c["name"] for s in scopes["scopes"] if s["name"] == SCOPE for c in s["collections"]),
    }


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--kv-port", type=int, default=11210)
    parser.add_argument("--query-port", type=int, default=8093)
    parser.add_argument("--management-port", type=int, default=8091)
    parser.add_argument("--user", default="application")
    parser.add_argument("--password", default="hunter2")
    parser.add_argument("--bucket", default="default")
    parser.add_argument("--profiles", type=int, default=2000)
    parser.add_argument("--threads", type=int, default=8)
    options = parser.parse_args()

    random.seed(7)
    admin = Admin(options.host, options.management_port, options.user, options.password)
    metrics = Metrics()
    results = {}
    failures = []

    def check(name, condition, detail=""):
        results.setdefault("invariants", {})[name] = {"ok": bool(condition), "detail": detail}
        if not condition:
            failures.append("%s %s" % (name, detail))
        print("%s  %-42s %s" % ("PASS" if condition else "FAIL", name, detail))

    print("== preparing collections ==")
    admin.ensure_scope(options.bucket, SCOPE)
    for collection in COLLECTIONS:
        admin.ensure_collection(options.bucket, SCOPE, collection)
    uids = admin.scope_uids(options.bucket, SCOPE)
    print("collections:", uids)

    # A realistic run starts from an empty scope. DELETE runs through the server, so the reset
    # itself exercises the mutation path rather than truncating a table behind its back.
    cleaner = query_client.Client(options.host, options.query_port, options.user, options.password)
    for collection in COLLECTIONS:
        status, body = cleaner.execute("DELETE FROM %s.%s.%s" % (options.bucket, SCOPE, collection))
        if status != 200:
            raise RuntimeError("could not clear %s: %s" % (collection, json.dumps(body)[:200]))

    print("\n== phase 1: concurrent load of %d profiles on %d connections ==" % (options.profiles, options.threads))
    written = set()
    elapsed = phase_load(
        options.host,
        options.kv_port,
        options.user,
        options.password,
        options.bucket,
        uids["profiles"],
        options.profiles,
        options.threads,
        metrics,
        written,
    )
    print("loaded %d documents in %.2fs (%.0f ops/s)" % (len(written), elapsed, len(written) / elapsed))
    check("all profiles written", len(written) == options.profiles, "%d/%d" % (len(written), options.profiles))

    print("\n== phase 2: mixed reads, CAS updates, counters, subdocuments ==")
    expected_visits = {}
    elapsed = phase_mixed(
        options.host,
        options.kv_port,
        options.user,
        options.password,
        options.bucket,
        uids["profiles"],
        uids["events"],
        uids["counters"],
        options.profiles,
        options.threads,
        metrics,
        expected_visits,
    )
    total_ops = sum(len(v) for v in metrics.latencies.values())
    print("mixed phase finished in %.2fs, %d operations" % (elapsed, total_ops))

    print("\n== phase 3: sessions with a 2 second TTL ==")
    visible, remaining = phase_sessions(
        options.host, options.kv_port, options.user, options.password, options.bucket, uids["sessions"], 200, metrics
    )
    check("sessions visible before expiry", visible == 200, "%d/200" % visible)
    check("sessions gone after expiry", remaining == 0, "%d still visible" % remaining)

    print("\n== phase 4: SQL++ over the loaded corpus ==")
    phase_query(options.host, options.query_port, options.user, options.password, options.bucket, metrics, results)
    check("document count matches load", results["count"] == options.profiles, str(results["count"]))
    check(
        "explicit nulls preserved",
        results["null_age"] > 0,
        "age IS NULL = %s" % results["null_age"],
    )
    check(
        "missing fields omitted",
        results["missing_tags"] > 0,
        "tags IS MISSING = %s" % results["missing_tags"],
    )
    check("group by city returns all cities", len(results["by_city"]) == len(CITIES), str(len(results["by_city"])))
    check(
        "counters are their own documents",
        results["counter_documents"] == len(CITIES),
        "%s counter documents" % results["counter_documents"],
    )
    check("unnest tags counts", results["top_tags"][0] > 0, str(results["top_tags"]))
    check("parameterised value is not SQL", results["injection"] == [], str(results["injection"]))
    check(
        "index keeps the answer",
        results["index"]["same_answer"],
        "%d rows, plan mentions index: %s" % (results["index"]["rows"], results["index"]["plan_mentions_index"]),
    )

    print("\n== phase 5: verifying what the workload should have produced ==")
    phase_verify(
        options.host,
        options.kv_port,
        options.user,
        options.password,
        options.bucket,
        uids["profiles"],
        uids["counters"],
        expected_visits,
        results,
    )
    check("no lost CAS updates", results["cas_mismatches"] == [], str(results["cas_mismatches"][:3]))
    check(
        "counters non-negative",
        all(value >= 0 for value in results["counters"].values()),
        str(results["counters"]),
    )

    print("\n== phase 6: management endpoints ==")
    phase_management(
        options.host, options.management_port, options.user, options.password, options.bucket, admin, results
    )
    # Other collections may legitimately exist (the migration rehearsal adds one); the check is
    # that management reports ours, not that the scope contains nothing else.
    check(
        "management reports our collections",
        set(COLLECTIONS) <= set(results["management"]["collections"]),
        str(results["management"]["collections"]),
    )

    print("\n== latency (per operation) ==")
    for row in metrics.report():
        print(
            "  %-18s n=%-5d p50=%7.2fms p95=%7.2fms p99=%7.2fms"
            % (row["operation"], row["count"], row["p50_ms"], row["p95_ms"], row["p99_ms"])
        )
    if metrics.expected:
        print("\nexpected non-success responses (asked for by the workload):")
        for status, count in sorted(metrics.expected.items()):
            print("  %-28s %d" % (status, count))
    if metrics.errors:
        print("\nunexpected errors:")
        for error, count in sorted(metrics.errors.items()):
            print("  %-28s %d" % (error, count))
    else:
        print("\nno unexpected protocol errors")

    print("\n== verdict ==")
    if failures:
        print("FAILED (%d):" % len(failures))
        for failure in failures:
            print("  " + failure)
        return 1
    print("all invariants held")
    print("\nindex plan excerpt:")
    print("  " + results["index_plan"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
