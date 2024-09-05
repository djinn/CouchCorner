defmodule CouchCorner.Core.UUIDTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Core.UUID

  test "v7 is formatted, versioned and time ordered" do
    a = UUID.v7()
    Process.sleep(2)
    b = UUID.v7()

    assert a =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    assert a < b
  end
end
