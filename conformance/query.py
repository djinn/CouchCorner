# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

"""Independent HTTP client for the SQL++ query endpoint.

This module deliberately shares nothing with the server: it speaks the documented request and
response shapes over HTTP and nothing else. A framing or encoding bug in the server cannot be
cancelled out by a matching bug here.

Only the standard library is used. The conformance repository must be installable on a machine
with no Couchbase tooling at all.
"""

import base64
import json
from urllib import error as urlerror
from urllib import parse as urlparse
from urllib import request as urlrequest


class QueryError(Exception):
    """The endpoint could not be reached or answered with something that is not JSON."""


class Client:
    def __init__(self, host, port, user, password, timeout=30, query_context=None, bucket=None):
        self.host = host
        self.port = port
        self.user = user
        self.password = password
        self.timeout = timeout
        self.query_context = query_context
        self.bucket = bucket

    def __repr__(self):
        return "query.Client(%s:%s)" % (self.host, self.port)

    def close(self):
        """Kept for symmetry with the binary-protocol client; HTTP holds no connection."""

    def execute(self, statement, args=None, readonly=None, context=None, timeout=None):
        payload = {"statement": statement}

        if args is not None:
            payload["args"] = json.dumps(args)

        query_context = context or self.query_context
        if query_context:
            payload["query_context"] = query_context

        if readonly is not None:
            payload["readonly"] = "true" if readonly else "false"

        if timeout is not None:
            payload["timeout"] = timeout

        body = urlparse.urlencode(payload).encode()
        url = "http://%s:%d/query/service" % (self.host, self.port)

        credentials = base64.b64encode(("%s:%s" % (self.user, self.password)).encode()).decode()
        headers = {
            "Content-Type": "application/x-www-form-urlencoded",
            "Authorization": "Basic " + credentials,
            "Accept": "application/json",
        }

        request = urlrequest.Request(url, data=body, headers=headers, method="POST")

        try:
            with urlrequest.urlopen(request, timeout=self.timeout) as response:
                return response.status, self._decode(response.read())
        except urlerror.HTTPError as http_error:
            return http_error.code, self._decode(http_error.read())
        except (urlerror.URLError, OSError) as transport_error:
            raise QueryError("%s:%d: %s" % (self.host, self.port, transport_error)) from transport_error

    @staticmethod
    def _decode(raw):
        if not raw:
            return {}
        try:
            return json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as decode_error:
            raise QueryError("response is not JSON: %r" % (raw[:120],)) from decode_error
