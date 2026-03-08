# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# Postgrex type module.
#
# JSONB is decoded to Elixir terms and encoded with Jason. Without an explicit type module
# Postgrex returns JSONB as a binary, which means every caller invents its own decoding and some
# forget to. There is one rule here: JSON goes in as a term and comes out as a term.
#
# NUMERIC is deliberately *not* customised. CAS and sequence numbers exceed `bigint`, so the
# storage layer selects them as text and parses them explicitly (`CouchCorner.Storage.Numeric`),
# which keeps unsigned 64-bit values out of reach of any signed decode.
Postgrex.Types.define(CouchCorner.Storage.Types, [], json: Jason)
