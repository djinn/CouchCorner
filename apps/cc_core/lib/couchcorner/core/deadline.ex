# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Deadline do
  @moduledoc """
  A monotonic deadline, threaded through a request.

  Every network-facing operation gets one. It is the only acceptable way to bound work: timers
  per request do not survive process moves, and wall-clock deadlines do not survive clock
  adjustments.
  """

  defstruct [:at_ms]

  @type t :: %__MODULE__{at_ms: integer()}

  @doc "A deadline `ms` milliseconds from now."
  @spec in_ms(non_neg_integer()) :: t()
  def in_ms(ms) when is_integer(ms) and ms >= 0 do
    %__MODULE__{at_ms: System.monotonic_time(:millisecond) + ms}
  end

  @doc "Milliseconds remaining, clamped at zero."
  @spec remaining_ms(t()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{at_ms: at_ms}) do
    max(at_ms - System.monotonic_time(:millisecond), 0)
  end

  @doc "True when the deadline has passed."
  @spec expired?(t()) :: boolean()
  def expired?(%__MODULE__{} = deadline), do: remaining_ms(deadline) == 0

  @doc """
  Remaining milliseconds for a timeout option, without returning zero (a zero timeout in most
  drivers means "no timeout"). Returns `:expired` when there is no time left.
  """
  @spec timeout_ms(t()) :: {:ok, pos_integer()} | :expired
  def timeout_ms(%__MODULE__{} = deadline) do
    case remaining_ms(deadline) do
      0 -> :expired
      ms -> {:ok, ms}
    end
  end
end
