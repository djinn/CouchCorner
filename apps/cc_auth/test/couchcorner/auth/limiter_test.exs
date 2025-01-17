defmodule CouchCorner.Auth.LimiterTest do
  use ExUnit.Case, async: false

  alias CouchCorner.Auth.Limiter

  setup do
    Limiter.reset_all()
    :ok
  end

  test "the first N attempts in a window are allowed, the next is not" do
    opts = [limit: 3, window_ms: 60_000]

    assert {:ok, 1} = Limiter.hit(:alice, opts)
    assert {:ok, 2} = Limiter.hit(:alice, opts)
    assert {:ok, 3} = Limiter.hit(:alice, opts)
    assert {:error, :rate_limited} = Limiter.hit(:alice, opts)
  end

  test "keys are independent" do
    opts = [limit: 1, window_ms: 60_000]
    assert {:ok, 1} = Limiter.hit(:alice, opts)
    assert {:error, :rate_limited} = Limiter.hit(:alice, opts)
    assert {:ok, 1} = Limiter.hit(:bob, opts)
  end

  test "count reports the current window without counting" do
    opts = [limit: 10, window_ms: 60_000]
    assert Limiter.count(:alice, opts) == 0
    Limiter.hit(:alice, opts)
    Limiter.hit(:alice, opts)
    assert Limiter.count(:alice, opts) == 2
  end

  test "a successful login can clear the counter" do
    opts = [limit: 1, window_ms: 60_000]
    {:ok, _} = Limiter.hit(:alice, opts)
    assert :ok = Limiter.reset(:alice)
    assert {:ok, 1} = Limiter.hit(:alice, opts)
  end

  test "a window boundary starts a fresh budget" do
    # 1 ms windows make the boundary deterministic without sleeping for a minute.
    opts = [limit: 1, window_ms: 1]
    {:ok, _} = Limiter.hit(:alice, opts)
    Process.sleep(5)
    assert {:ok, 1} = Limiter.hit(:alice, opts)
  end

  test "the table is owned by a supervised process" do
    assert Limiter.ready?()
    assert Process.whereis(Limiter) |> is_pid()
  end
end
