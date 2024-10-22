defmodule CouchCorner.Core.TypesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  import Bitwise

  alias CouchCorner.Core.{CAS, Clock, Counter, JSON, Namespace, VBucket}

  test "CAS is epoch << 48 plus value, and never collides across epochs" do
    cas = CAS.compose(3, 42)
    assert CAS.decompose(cas) == {3, 42}
    assert CAS.compose(3, 42) != CAS.compose(4, 42)
    assert CAS.parse(Integer.to_string(cas)) == {:ok, cas}
    assert CAS.parse(-1) == :error
    assert CAS.parse(CAS.max() + 1) == :error
  end

  property "CAS round trips through decomposition" do
    check all(
            epoch <- integer(1..65_535),
            value <- integer(0..((1 <<< 48) - 1))
          ) do
      assert {^epoch, ^value} = CAS.decompose(CAS.compose(epoch, value))
    end
  end

  test "vbucket mapping is stable and within range" do
    assert VBucket.vbucket("customer-001") == rem(:erlang.crc32("customer-001"), 1024)
    assert VBucket.vbucket("customer-001") < 1024
    assert_raise ArgumentError, fn -> VBucket.vbucket("key", 1000) end
  end

  property "every key maps inside the vBucket range" do
    check all(key <- binary(min_length: 1, max_length: 64)) do
      vb = VBucket.vbucket(key)
      assert vb in 0..1023
    end
  end

  test "expiry boundary is 30 days" do
    now = ~U[2026-12-02 00:00:00Z]
    assert Clock.expiry_to_timestamp(0, now) == nil
    assert Clock.expiry_to_timestamp(60, now) == DateTime.add(now, 60, :second)

    assert Clock.expiry_to_timestamp(Clock.relative_expiry_limit(), now) ==
             DateTime.add(now, Clock.relative_expiry_limit(), :second)

    absolute = DateTime.to_unix(now) + Clock.relative_expiry_limit() + 1
    assert Clock.expiry_to_timestamp(absolute, now) == DateTime.from_unix!(absolute)
  end

  test "counter wraps as unsigned 64 bit" do
    assert Counter.encode(1) == <<0, 0, 0, 0, 0, 0, 0, 1>>
    assert Counter.decode(<<0, 0, 0, 0, 0, 0, 0, 1>>) == {:ok, 1}
    assert Counter.decode("1") == {:error, :invalid_counter}
    assert Counter.apply_delta(Counter.max(), 2) == 1
    assert Counter.apply_delta(0, Counter.negate(1)) == Counter.max()
  end

  test "namespace parsing handles escaped keyspaces" do
    assert {:ok, ns} = Namespace.parse("customers.inventory.profiles")
    assert ns.bucket == "customers"
    assert ns.scope == "inventory"
    assert ns.collection == "profiles"
    assert Namespace.path(ns) == "customers.inventory.profiles"

    assert {:ok, %{scope: "_default"}} = Namespace.parse("default")
    assert {:error, :invalid_keyspace} = Namespace.parse("a.b.c.d")
    assert {:error, :invalid_keyspace} = Namespace.parse("`unterminated")
  end

  test "canonical JSON sorts keys so digests are stable" do
    assert JSON.canonical(%{"b" => 1, "a" => 2}) == ~s({"a":2,"b":1})
    assert JSON.digest(%{"a" => 2, "b" => 1}) == JSON.digest(%{"b" => 1, "a" => 2})
    assert JSON.decode("{oops") == {:error, :invalid_json}
  end
end
