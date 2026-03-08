# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Clock do
  @moduledoc """
  Time helpers.

  Couchbase expiry has two encodings: a relative number of seconds, and an absolute Unix
  timestamp. The boundary is 30 days: values at or below 30 days are relative. Getting this
  wrong silently changes retention, so the conversion lives in one place with tests.
  """

  @thirty_days 2_592_000

  @doc "Current UTC time with microsecond precision."
  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now()

  @doc "Current Unix time in seconds."
  @spec unix_now() :: integer()
  def unix_now, do: System.os_time(:second)

  @doc "Monotonic milliseconds, for deadlines and latency measurement."
  @spec monotonic_ms() :: integer()
  def monotonic_ms, do: System.monotonic_time(:millisecond)

  @doc "Monotonic microseconds."
  @spec monotonic_us() :: integer()
  def monotonic_us, do: System.monotonic_time(:microsecond)

  @doc """
  Convert a protocol expiry value to an absolute UTC timestamp.

    * `0` means "no expiry" and returns `nil`;
    * `1..2592000` is relative seconds from `now`;
    * anything larger is an absolute Unix timestamp in seconds.

  A value in the past yields a timestamp in the past, which callers treat as expired. This is
  deliberate: silently dropping a past expiry would resurrect documents.
  """
  @spec expiry_to_timestamp(non_neg_integer(), DateTime.t()) :: DateTime.t() | nil
  def expiry_to_timestamp(0, _now), do: nil

  def expiry_to_timestamp(seconds, now) when is_integer(seconds) and seconds > 0 do
    if seconds <= @thirty_days do
      DateTime.add(now, seconds, :second)
    else
      DateTime.from_unix!(seconds, :second)
    end
  end

  @doc """
  Convert an absolute timestamp back to a protocol expiry value for a given `now`.
  Past timestamps return `1` (one second in the future at the time of the call would be wrong;
  returning a value that is already past is what the protocol requires).
  """
  @spec timestamp_to_expiry(DateTime.t() | nil, DateTime.t()) :: non_neg_integer()
  def timestamp_to_expiry(nil, _now), do: 0

  def timestamp_to_expiry(%DateTime{} = at, now) do
    diff = DateTime.diff(at, now, :second)
    if diff <= 0, do: 1, else: diff
  end

  @doc "The 30-day relative/absolute boundary."
  @spec relative_expiry_limit() :: pos_integer()
  def relative_expiry_limit, do: @thirty_days

  @doc """
  Apply the effective TTL ceiling: bucket and collection maximum TTLs both reduce the lifetime
  of a document. A configured maximum of `0` means "no ceiling".
  """
  @spec cap_expiry(DateTime.t() | nil, [non_neg_integer()], DateTime.t()) :: DateTime.t() | nil
  def cap_expiry(expires_at, ceilings, now) do
    ceilings
    |> Enum.reject(&(&1 in [nil, 0]))
    |> Enum.reduce(expires_at, fn seconds, acc ->
      cap = DateTime.add(now, seconds, :second)
      if acc == nil or DateTime.compare(cap, acc) == :lt, do: cap, else: acc
    end)
  end
end
