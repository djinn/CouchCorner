defmodule CouchCorner.Core.BoundedTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Core.Bounded

  test "take_up_to reports truncation without materialising the tail" do
    assert Bounded.take_up_to(1..10, 3) == {[1, 2, 3], true}
    assert Bounded.take_up_to(1..3, 3) == {[1, 2, 3], false}
    assert Bounded.take_up_to(Stream.cycle([:x]), 2) == {[:x, :x], true}
    assert Bounded.take_up_to([], 5) == {[], false}
  end

  test "rate limiter allows up to the limit inside a window" do
    table = :ets.new(:rl_test, [:public, :set])
    assert {:ok, 1} = Bounded.hit(table, "alice", 2, 60_000)
    assert {:ok, 2} = Bounded.hit(table, "alice", 2, 60_000)
    assert {:error, :rate_limited} = Bounded.hit(table, "alice", 2, 60_000)
    assert {:ok, 1} = Bounded.hit(table, "bob", 2, 60_000)
  end
end
