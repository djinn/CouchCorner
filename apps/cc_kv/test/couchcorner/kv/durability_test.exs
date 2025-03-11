defmodule CouchCorner.KV.DurabilityTest do
  use ExUnit.Case, async: true

  alias CouchCorner.KV.Durability

  @single [durability_profile: "single-primary"]
  @replica [durability_profile: "synchronous-replica"]

  test "level 0 and majority are honoured on a single primary" do
    assert :ok = Durability.check(0, @single)
    assert :ok = Durability.check(1, @single)
  end

  test "levels that need a replica are refused, not downgraded" do
    assert {:error, %{kind: :durability_impossible, status: :durability_impossible}} =
             Durability.check(2, @single)

    assert {:error, %{kind: :durability_impossible}} = Durability.check(3, @single)
  end

  test "a synchronous-replica profile honours every level" do
    for level <- 0..3, do: assert(:ok = Durability.check(level, @replica))
  end

  test "unknown and non-integer levels are invalid, not impossible" do
    for level <- [4, -1, 99] do
      assert {:error, %{kind: :durability_invalid_level}} = Durability.check(level, @single)
    end

    assert {:error, %{kind: :durability_invalid_level}} = Durability.check("majority", @single)
  end

  test "supported_levels reflects the profile" do
    assert Durability.supported_levels(@single) == [:none, :majority]

    assert Durability.supported_levels(@replica) == [
             :none,
             :majority,
             :majority_and_persist_active,
             :persist_to_majority
           ]
  end

  test "an unknown profile raises at boot rather than defaulting" do
    assert_raise CouchCorner.Core.Error, ~r/Unknown durability profile/, fn ->
      Durability.profile("eventually-consistent")
    end
  end

  test "level names follow the protocol" do
    assert Durability.level_name(1) == :majority
    assert Durability.level_name(3) == :persist_to_majority
    assert Durability.level_name(7) == :unknown
  end
end
