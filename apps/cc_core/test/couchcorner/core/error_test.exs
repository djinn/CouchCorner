defmodule CouchCorner.Core.ErrorTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Core.Error

  test "every catalogue kind has a complete mapping" do
    for kind <- Error.kinds() do
      error = Error.new(kind)
      assert error.status != nil
      assert error.http_status in 400..599
      assert is_integer(error.query_code)
      assert error.message != ""
    end
  end

  test "not found maps to 404 on HTTP and KEY_ENOENT on the wire" do
    error = Error.new(:key_not_found)
    assert error.status == :key_enoent
    assert error.http_status == 404
    assert error.query_code == 12004
  end

  test "query body is Couchbase shaped" do
    body = Error.new(:cas_mismatch) |> Error.to_query_map("req-1")
    assert body["status"] == "errors"
    assert [%{"code" => 12009, "msg" => "CAS mismatch"}] = body["errors"]
  end

  test "http body leaks no details" do
    body = Error.new(:internal, details: %{sql: "select secret"}) |> Error.to_http_map()
    refute inspect(body) =~ "secret"
  end

  test "arbitrary reasons become internal errors with redacted details" do
    error = Error.from_reason(%{password: "hunter2", message: "boom"})
    assert error.kind == :internal
    assert error.details.reason == %{password: "[redacted]", message: "boom"}
  end

  test "unknown override keys fail loudly" do
    assert_raise ArgumentError, fn -> Error.new(:internal, bogus: 1) end
  end

  test "a struct reason becomes a typed error instead of crashing the boundary" do
    reason = %RuntimeError{message: "pool exhausted"}

    error = Error.from_reason(reason)

    assert error.kind == :internal
    assert error.details.reason[:message] == "pool exhausted"
  end

  test "secrets in a reason are redacted before they reach a log or a response" do
    error = Error.from_reason({:error, %{password: "hunter2", host: "db.example"}})

    assert error.details.reason[:password] == "[redacted]"
    assert error.details.reason[:host] == "db.example"
  end
end
