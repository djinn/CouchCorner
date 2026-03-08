# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Minimal, independent memcached/Couchbase binary-protocol client.

The conformance suite is required to be independent of the implementation it tests
(docs/decisions/0002-conformance-separation.md), so this module implements the wire format
itself: a 24-byte header, standard magic 0x80/0x81, SASL over SCRAM-SHA-256, and the KV
opcodes the cases use.

It deliberately does not support flexible framing yet. The framing cases live in the Rust/Elixir
unit suites until the independent client grows flexible framing; pretending otherwise would
mean a comparator that cannot see the difference.
"""

import base64
import hashlib
import hmac
import json
import os
import socket
import struct
import time

MAGIC_REQ = 0x80
MAGIC_RES = 0x81

OP = {
    "get": 0x00,
    "set": 0x01,
    "add": 0x02,
    "replace": 0x03,
    "delete": 0x04,
    "increment": 0x05,
    "decrement": 0x06,
    "quit": 0x07,
    "getq": 0x09,
    "noop": 0x0A,
    "version": 0x0B,
    "getk": 0x0C,
    "getkq": 0x0D,
    "append": 0x0E,
    "prepend": 0x0F,
    "setq": 0x11,
    "addq": 0x12,
    "replaceq": 0x13,
    "deleteq": 0x14,
    "incrementq": 0x15,
    "decrementq": 0x16,
    "quitq": 0x17,
    "appendq": 0x19,
    "prependq": 0x1A,
    "touch": 0x1C,
    "gat": 0x1D,
    "hello": 0x1F,
    "sasl_list_mechs": 0x20,
    "sasl_auth": 0x21,
    "sasl_step": 0x22,
    "select_bucket": 0x89,
    "get_random_key": 0xB6,
    "subdoc_get": 0xC5,
    "subdoc_exists": 0xC6,
    "subdoc_dict_add": 0xC7,
    "subdoc_dict_upsert": 0xC8,
    "subdoc_delete": 0xC9,
    "subdoc_replace": 0xCA,
    "subdoc_array_push_last": 0xCB,
    "subdoc_array_push_first": 0xCC,
    "subdoc_array_insert": 0xCD,
    "subdoc_array_add_unique": 0xCE,
    "subdoc_counter": 0xCF,
    "subdoc_multi_lookup": 0xD0,
    "subdoc_multi_mutation": 0xD1,
    "subdoc_get_count": 0xD2,
    "get_cluster_config": 0xB5,
    "get_error_map": 0xFE,
}

STATUS = {
    0x0000: "SUCCESS",
    0x0001: "KEY_ENOENT",
    0x0002: "KEY_EEXISTS",
    0x0003: "E2BIG",
    0x0004: "EINVAL",
    0x0005: "NOT_STORED",
    0x0006: "DELTA_BADVAL",
    0x0007: "NOT_MY_VBUCKET",
    0x0008: "NO_BUCKET",
    0x0009: "LOCKED",
    0x000C: "WOULD_THROTTLE",
    0x000D: "CONFIG_ONLY",
    0x000F: "CAS_VALUE_INVALID",
    0x001F: "AUTH_STALE",
    0x0020: "AUTH_ERROR",
    0x0021: "AUTH_CONTINUE",
    0x0022: "ERANGE",
    0x0023: "ROLLBACK",
    0x0024: "EACCESS",
    0x0025: "NOT_INITIALIZED",
    0x0081: "UNKNOWN_COMMAND",
    0x0082: "ENOMEM",
    0x0083: "NOT_SUPPORTED",
    0x0084: "EINTERNAL",
    0x0085: "EBUSY",
    0x0086: "TMPFAIL",
    0x0088: "UNKNOWN_COLLECTION",
    0x00A0: "DURABILITY_INVALID_LEVEL",
    0x00A1: "DURABILITY_IMPOSSIBLE",
    0x00A2: "SYNC_WRITE_IN_PROGRESS",
    0x00A3: "SYNC_WRITE_AMBIGUOUS",
    0x00A4: "SYNC_WRITE_RECOMMIT_IN_PROGRESS",
    0x00C0: "SUBDOC_PATH_NOT_FOUND",
    0x00C1: "SUBDOC_PATH_EXISTS",
    0x00C2: "SUBDOC_VALUE_TOO_DEEP",
    0x00C3: "SUBDOC_INVALID_PATH",
    0x00C4: "SUBDOC_PATH_MISMATCH",
    0x00C5: "SUBDOC_DOC_TOO_DEEP",
    0x00C6: "SUBDOC_DOC_NOT_JSON",
    0x00C7: "SUBDOC_NUMBER_TOO_BIG",
    0x00C8: "SUBDOC_DELTA_INVALID",
    0x00C9: "SUBDOC_PATH_INVALID",
    0x00CA: "SUBDOC_PATH_TOO_BIG",
    0x00CB: "SUBDOC_INVALID_COMBO",
    0x00CC: "SUBDOC_BAD_MULTI",
    0x00CD: "SUBDOC_SUCCESS_DELETED",
    0x00D3: "SUBDOC_MULTI_PATH_FAILURE_DELETED",
}

# SDK-level error names that map onto the same wire status. CAS mismatch is KEY_EEXISTS on the
# wire; the SDKs turn it into CasMismatch because the request carried a CAS.
ALIASES = {
    "CAS_MISMATCH": {"KEY_EEXISTS"},
    "DOCUMENT_NOT_FOUND": {"KEY_ENOENT"},
    "DOCUMENT_EXISTS": {"KEY_EEXISTS"},
}


class ProtocolError(Exception):
    pass


class Response:
    def __init__(self, opcode, status, cas, extras, key, value, datatype=0):
        self.opcode = opcode
        self.status = status
        self.cas = cas
        self.extras = extras
        self.key = key
        self.value = value
        self.datatype = datatype

    @property
    def status_name(self):
        return STATUS.get(self.status, "STATUS_0x%04X" % self.status)

    @property
    def ok(self):
        return self.status == 0

    def json(self):
        return json.loads(self.value.decode("utf-8"))

    def flags(self):
        if len(self.extras) >= 4:
            return struct.unpack(">I", self.extras[:4])[0]
        return None

    def counter(self):
        if len(self.value) != 8:
            raise ProtocolError("counter response was not 8 bytes")
        return struct.unpack(">Q", self.value)[0]


class Client:
    def __init__(self, host="127.0.0.1", port=11210, timeout=10.0):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.buffer = b""
        self.opaque = 0
        # Once the collections feature is negotiated, every data key carries a ULEB128
        # collection-id prefix. 0 is the bucket's _default collection.
        self.collection_id = 0

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    # -- framing ------------------------------------------------------------

    def _recv_exact(self, size):
        while len(self.buffer) < size:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ProtocolError("connection closed while reading")
            self.buffer += chunk
        data, self.buffer = self.buffer[:size], self.buffer[size:]
        return data

    def _request(self, opcode, key=b"", extras=b"", value=b"", cas=0, datatype=0, vbucket=0):
        self.opaque = (self.opaque + 1) & 0xFFFFFFFF
        if isinstance(key, str):
            key = key.encode()
        body = extras + key + value
        header = struct.pack(
            ">BBHBBHIIQ",
            MAGIC_REQ,
            opcode,
            len(key),
            len(extras),
            datatype,
            vbucket,
            len(body),
            self.opaque,
            cas,
        )
        self.sock.sendall(header + body)
        return self._response()

    def _response(self):
        header = self._recv_exact(24)
        magic, opcode, key_len, extras_len, datatype, status, body_len, opaque, cas = struct.unpack(
            ">BBHBBHIIQ", header
        )
        if magic != MAGIC_RES:
            raise ProtocolError("unexpected response magic 0x%02x" % magic)
        body = self._recv_exact(body_len)
        extras = body[:extras_len]
        key = body[extras_len : extras_len + key_len]
        value = body[extras_len + key_len :]
        return Response(opcode, status, cas, extras, key, value, datatype)

    # -- bootstrap ----------------------------------------------------------

    def hello(self, features):
        payload = b"".join(struct.pack(">H", feature) for feature in features)
        response = self._request(OP["hello"], key=b"conformance", value=payload)
        if not response.ok:
            raise ProtocolError("HELLO failed: %s" % response.status_name)
        return [struct.unpack(">H", response.value[i : i + 2])[0] for i in range(0, len(response.value), 2)]

    def list_mechs(self):
        response = self._request(OP["sasl_list_mechs"])
        if not response.ok:
            raise ProtocolError("SASL_LIST_MECHS failed: %s" % response.status_name)
        return response.value.decode().split(" ")

    def authenticate(self, username, password):
        mechanisms = self.list_mechs()
        if "SCRAM-SHA-256" not in mechanisms:
            raise ProtocolError("server does not offer SCRAM-SHA-256: %r" % (mechanisms,))
        self._scram(username, password)

    def _scram(self, username, password):
        nonce = base64.b64encode(os.urandom(18)).decode().rstrip("=")
        client_first_bare = "n=%s,r=%s" % (username, nonce)
        client_first = "n,," + client_first_bare

        response = self._request(OP["sasl_auth"], key=b"SCRAM-SHA-256", value=client_first.encode())
        if response.status != 0x21:
            raise ProtocolError("SCRAM did not continue: %s" % response.status_name)
        server_first = response.value.decode()

        attrs = dict(part.split("=", 1) for part in server_first.split(","))
        server_nonce = attrs["r"]
        if not server_nonce.startswith(nonce):
            raise ProtocolError("server nonce does not extend the client nonce")
        salt = base64.b64decode(attrs["s"])
        iterations = int(attrs["i"])

        salted = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations, 32)
        client_key = hmac.new(salted, b"Client Key", hashlib.sha256).digest()
        stored_key = hashlib.sha256(client_key).digest()
        without_proof = "c=biws,r=%s" % server_nonce
        auth_message = ",".join([client_first_bare, server_first, without_proof]).encode()
        client_signature = hmac.new(stored_key, auth_message, hashlib.sha256).digest()
        proof = bytes(a ^ b for a, b in zip(client_key, client_signature))
        client_final = without_proof + ",p=" + base64.b64encode(proof).decode()

        response = self._request(OP["sasl_step"], value=client_final.encode())
        if not response.ok:
            raise ProtocolError("SCRAM failed: %s" % response.status_name)

        server_key = hmac.new(salted, b"Server Key", hashlib.sha256).digest()
        expected = hmac.new(server_key, auth_message, hashlib.sha256).digest()
        server_final = response.value.decode()
        if not server_final.startswith("v="):
            raise ProtocolError("no server signature in SCRAM final")
        if not hmac.compare_digest(
            base64.b64decode(server_final[2:]), expected
        ):
            raise ProtocolError("SCRAM server signature mismatch")

    def select_bucket(self, bucket):
        response = self._request(OP["select_bucket"], key=bucket)
        if not response.ok:
            raise ProtocolError("SELECT_BUCKET %s failed: %s" % (bucket, response.status_name))
        return response

    # -- operations ---------------------------------------------------------

    def _key(self, key):
        """A data key as the server sees it: collection id prefix plus document key."""
        return uleb128(self.collection_id) + key_as_bytes(key)

    def get(self, key, collection_id=None):
        if collection_id is not None:
            return self._request(OP["get"], key=uleb128(collection_id) + key_as_bytes(key))
        return self._request(OP["get"], key=self._key(key))

    def getk(self, key):
        return self._request(OP["getk"], key=self._key(key))

    def set(self, key, value, flags=0, expiry=0, cas=0, datatype=0):
        extras = struct.pack(">II", flags, expiry)
        return self._request(OP["set"], key=self._key(key), extras=extras, value=value, cas=cas, datatype=datatype)

    def add(self, key, value, flags=0, expiry=0, datatype=0):
        extras = struct.pack(">II", flags, expiry)
        return self._request(OP["add"], key=self._key(key), extras=extras, value=value, datatype=datatype)

    def replace(self, key, value, cas=0, flags=0, expiry=0, datatype=0):
        extras = struct.pack(">II", flags, expiry)
        return self._request(OP["replace"], key=self._key(key), extras=extras, value=value, cas=cas, datatype=datatype)

    def delete(self, key, cas=0):
        return self._request(OP["delete"], key=self._key(key), cas=cas)

    def touch(self, key, expiry, cas=0):
        return self._request(OP["touch"], key=self._key(key), extras=struct.pack(">I", expiry), cas=cas)

    def get_and_touch(self, key, expiry, cas=0):
        return self._request(OP["gat"], key=self._key(key), extras=struct.pack(">I", expiry), cas=cas)

    def counter(self, key, delta=1, initial=0, expiry=0, decrement=False):
        extras = struct.pack(">QQI", delta, initial, expiry)
        opcode = OP["decrement"] if decrement else OP["increment"]
        return self._request(opcode, key=self._key(key), extras=extras)

    def append(self, key, value, cas=0):
        return self._request(OP["append"], key=self._key(key), value=value, cas=cas)

    def prepend(self, key, value, cas=0):
        return self._request(OP["prepend"], key=self._key(key), value=value, cas=cas)

    def get_cluster_config(self):
        return self._request(OP["get_cluster_config"])

    def get_error_map(self):
        return self._request(OP["get_error_map"])

    def get_random_key(self):
        return self._request(OP["get_random_key"], extras=b"\x00\x00\x00\x00")

    # -- quiet operations and pipelining ------------------------------------

    def set_quiet(self, key, value, flags=0, expiry=0, cas=0, datatype=0):
        extras = struct.pack(">II", flags, expiry)
        return self._request(OP["setq"], key=self._key(key), extras=extras, value=value, cas=cas, datatype=datatype)

    def get_quiet(self, key):
        return self._request(OP["getq"], key=self._key(key))

    def noop(self):
        return self._request(OP["noop"])

    def raw(self, opcode, key=b"", extras=b"", value=b"", cas=0, datatype=0):
        """Send an arbitrary opcode. Used to prove unknown commands do not close the socket."""
        return self._request(opcode, key=key, extras=extras, value=value, cas=cas, datatype=datatype)

    def pipeline(self, requests, terminator="noop"):
        """Send requests back to back, then a NOOP, and read until the NOOP response.

        A quiet request that succeeds produces no response at all, so the number and order of
        responses is itself the assertion: this method returns every frame up to and including
        the NOOP, and the caller can check the sequence.
        """
        opaque = self.opaque
        sent = []

        for request in requests:
            opaque = (opaque + 1) & 0xFFFFFFFF
            sent.append((opaque, encode_request(request, opaque)))
            if terminator is None:
                break

        final_opaque = None
        if terminator == "noop":
            final_opaque = (opaque + 1) & 0xFFFFFFFF
            sent.append((final_opaque, encode_request({"operation": "noop"}, final_opaque)))

        self.sock.sendall(b"".join(payload for _, payload in sent))

        responses = []
        while True:
            response = self._response()
            responses.append(response)
            if final_opaque is not None and response.opcode == OP["noop"]:
                break
            if final_opaque is None and len(responses) == len(sent):
                break

        self.opaque = final_opaque if final_opaque is not None else opaque
        return responses

    # -- subdocuments -------------------------------------------------------

    def subdoc(self, operation, key, path, value=None, flags=0, expiry=0):
        path_bytes = path.encode()
        extras = struct.pack(">HB", len(path_bytes), flags)
        if expiry:
            extras += struct.pack(">I", expiry)
        body = path_bytes + (value or b"")
        return self._request(OP[operation], key=self._key(key), extras=extras, value=body)

    def subdoc_multi_lookup(self, key, operations):
        return self._request(
            OP["subdoc_multi_lookup"], key=self._key(key), value=encode_lookup_specs(operations)
        )

    def subdoc_multi_mutation(self, key, operations, expiry=0):
        extras = struct.pack(">I", expiry) if expiry else b""
        return self._request(
            OP["subdoc_multi_mutation"],
            key=self._key(key),
            extras=extras,
            value=encode_mutation_specs(operations),
        )

    # -- collections --------------------------------------------------------

    def get_in_collection(self, collection_id, key):
        return self._request(OP["get"], key=uleb128(collection_id) + key_as_bytes(key))

    def set_in_collection(self, collection_id, key, value, flags=0, expiry=0, datatype=0):
        extras = struct.pack(">II", flags, expiry)
        return self._request(
            OP["set"],
            key=uleb128(collection_id) + key_as_bytes(key),
            extras=extras,
            value=value,
            datatype=datatype,
        )


def encode_lookup_specs(operations):
    out = b""
    for operation in operations:
        opcode = OP[operation["op"]]
        path = operation["path"].encode()
        out += struct.pack(">BBH", opcode, operation.get("flags", 0), len(path)) + path
    return out


def encode_mutation_specs(operations):
    out = b""
    for operation in operations:
        opcode = OP[operation["op"]]
        path = operation["path"].encode()
        value = operation.get("value", b"")
        if isinstance(value, str):
            value = value.encode()
        out += struct.pack(">BBHI", opcode, operation.get("flags", 0), len(path), len(value))
        out += path + value
    return out


def parse_lookup_results(body):
    """Split a multi-lookup response body into per-path results.

    A failing path carries a length of zero, and semantically carries no value
    at all - a missing path is not an empty string.  We report ``None`` so a
    case never has to distinguish "absent" from "empty" by byte length.
    """
    results = []
    while body:
        status, length = struct.unpack(">HI", body[:6])
        value = body[6 : 6 + length]
        results.append(
            {
                "status": STATUS.get(status, "STATUS_0x%04X" % status),
                "value": value if status == 0 else None,
            }
        )
        body = body[6 + length :]
    return results


def key_as_bytes(key):
    return key.encode() if isinstance(key, str) else key


def uleb128(value):
    """LEB128 as used by the collections feature for the collection-id key prefix."""
    if value < 0:
        raise ProtocolError("collection id cannot be negative")
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


QUIET_OPCODE = {
    "get": OP["getq"],
    "getk": OP["getkq"],
    "set": OP["setq"],
    "add": OP["addq"],
    "replace": OP["replaceq"],
    "delete": OP["deleteq"],
    "increment": OP["incrementq"],
    "decrement": OP["decrementq"],
    "append": OP["appendq"],
    "prepend": OP["prependq"],
}


def encode_request(request, opaque):
    """Encode one pipelined request without sending it."""
    operation = request["operation"]
    opcode = QUIET_OPCODE.get(operation, OP[operation]) if request.get("quiet") else OP[operation]
    key = uleb128(request.get("collection_id", 0)) + key_as_bytes(request.get("key", b""))
    extras = request.get("extras", b"")
    value = request.get("value", b"")
    cas = request.get("cas", 0)
    datatype = request.get("datatype", 0)
    body = extras + key + value
    header = struct.pack(
        ">BBHBBHIIQ",
        MAGIC_REQ,
        opcode,
        len(key),
        len(extras),
        datatype,
        0,
        len(body),
        opaque,
        cas,
    )
    return header + body


def connect(host, port, username, password, bucket):
    client = Client(host, port)
    client.hello([0x01, 0x03, 0x04, 0x06, 0x07, 0x08, 0x0B, 0x11])
    client.authenticate(username, password)
    client.select_bucket(bucket)
    return client
