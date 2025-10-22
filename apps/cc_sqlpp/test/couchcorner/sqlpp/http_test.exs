defmodule CouchCorner.SQLPP.HTTPTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Auth.Users
  alias CouchCorner.SQLPP.{Listener, TestSupport}

  @ref :cc_query_http_test

  setup_all do
    Application.put_env(:cc_auth, :password_iterations, 1_000)

    case Listener.start_link(ref: @ref, port: 0, ip: {127, 0, 0, 1}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    port = Listener.port(@ref)
    username = "query_user_#{System.unique_integer([:positive])}"

    {:ok, _user} =
      Users.create(username, "hunter2",
        roles: ["query_select", "query_insert", "query_update", "query_delete"]
      )

    on_exit(fn ->
      CouchCorner.Storage.Pools.query!(
        :admin,
        "DELETE FROM cc_security.users WHERE username = $1",
        [username]
      )
    end)

    {:ok, port: port, username: username}
  end

  setup do
    TestSupport.reset!()
    TestSupport.seed!(TestSupport.ns())
    :ok
  end

  defp post(port, params, opts) do
    body = URI.encode_query(params)

    headers =
      [{"Content-Type", "application/x-www-form-urlencoded"}] ++
        if(Keyword.get(opts, :auth, true), do: [{"Authorization", basic(opts)}], else: [])

    request(port, "POST", "/query/service", headers, body)
  end

  defp basic(opts) do
    username = Keyword.fetch!(opts, :username)
    password = Keyword.get(opts, :password, "hunter2")
    "Basic " <> Base.encode64("#{username}:#{password}")
  end

  defp request(port, method, path, headers, body, socket \\ nil) do
    socket = socket || connect(port)

    head = [
      "#{method} #{path} HTTP/1.1\r\n",
      "Host: 127.0.0.1\r\n",
      Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end),
      "Content-Length: #{byte_size(body)}\r\n",
      "Connection: keep-alive\r\n\r\n"
    ]

    :ok = :gen_tcp.send(socket, [head, body])

    {response, leftover} = read_response(socket, "")
    {response, socket, leftover}
  end

  defp connect(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw])
    socket
  end

  defp read_response(socket, buffer) do
    case :binary.match(buffer, "\r\n\r\n") do
      :nomatch ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        read_response(socket, buffer <> data)

      {position, 4} ->
        head = binary_part(buffer, 0, position)
        rest = binary_part(buffer, position + 4, byte_size(buffer) - position - 4)

        [status_line | header_lines] = String.split(head, "\r\n")
        [_, status | _] = String.split(status_line, " ")

        headers =
          Map.new(header_lines, fn line ->
            [name, value] = :binary.split(line, ":")
            {String.downcase(name), String.trim(value)}
          end)

        length = String.to_integer(Map.fetch!(headers, "content-length"))
        {body, leftover} = read_body(socket, rest, length)

        {{String.to_integer(status), headers, Jason.decode!(body)}, leftover}
    end
  end

  defp read_body(_socket, buffer, length) when byte_size(buffer) >= length do
    {binary_part(buffer, 0, length), binary_part(buffer, length, byte_size(buffer) - length)}
  end

  defp read_body(socket, buffer, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, buffer <> data, length)
  end

  test "a form-encoded query returns results, identifiers and metrics", %{
    port: port,
    username: username
  } do
    {response, _socket, _rest} =
      post(port, %{"statement" => "SELECT name FROM default ORDER BY name"}, username: username)

    assert {200, headers, body} = response
    assert headers["content-type"] == "application/json"
    assert body["status"] == "success"
    assert body["clientContextID"] == body["requestID"]
    assert body["requestID"] =~ ~r/^[0-9a-f-]{36}$/
    assert Enum.map(body["results"], & &1["name"]) == ["Alice", "Bob", "Carol", "Dan"]
    assert body["metrics"]["resultCount"] == 4
    assert is_binary(body["metrics"]["elapsedTime"])
  end

  test "clientContextID is echoed", %{port: port, username: username} do
    {response, _, _} =
      post(port, %{"statement" => "SELECT RAW 1 AS one", "client_context_id" => "client-123"},
        username: username
      )

    assert {200, _, body} = response
    assert body["clientContextID"] == "client-123"
  end

  test "JSON bodies and positional args are accepted", %{port: port, username: username} do
    body =
      Jason.encode!(%{"statement" => "SELECT name FROM default WHERE age = $1", "args" => [34]})

    headers = [{"Content-Type", "application/json"}, {"Authorization", basic(username: username)}]
    {response, _, _} = request(port, "POST", "/query/service", headers, body)

    assert {200, _, %{"results" => [%{"name" => "Alice"}]}} = response
  end

  test "named args may arrive as a JSON string", %{port: port, username: username} do
    {response, _, _} =
      post(
        port,
        %{
          "statement" => "SELECT name FROM default WHERE city = $city",
          "args" => ~s|{"city":"Hobart"}|
        },
        username: username
      )

    assert {200, _, %{"results" => [%{"name" => "Dan"}]}} = response
  end

  test "a query without credentials is a 401 with a challenge", %{port: port} do
    {response, _, _} = post(port, %{"statement" => "SELECT 1"}, auth: false)
    assert {401, headers, body} = response
    assert headers["www-authenticate"] == ~s|Basic realm="Couchbase"|
    assert body["status"] == "errors"
  end

  test "a bad password is a 401 and does not reveal which part was wrong", %{
    port: port,
    username: username
  } do
    {response, _, _} =
      post(port, %{"statement" => "SELECT 1"}, username: username, password: "wrong")

    assert {401, _, body} = response
    assert [%{"msg" => "Authentication failure"} | _] = body["errors"]
  end

  test "a statement is required", %{port: port, username: username} do
    {response, _, _} = post(port, %{}, username: username)
    assert {400, _, body} = response
    assert [%{"code" => 1040} | _] = body["errors"]
  end

  test "a syntax error keeps the query error shape", %{port: port, username: username} do
    {response, _, _} = post(port, %{"statement" => "SELECT FROM"}, username: username)
    assert {400, _, body} = response
    assert [%{"code" => 1000, "msg" => message} | _] = body["errors"]
    assert message =~ "line 1"
  end

  test "readonly refuses a mutation", %{port: port, username: username} do
    {response, _, _} =
      post(port, %{"statement" => "DELETE FROM default WHERE name = 'Alice'", "readonly" => "true"},
        username: username
      )

    assert {400, _, body} = response
    assert [%{"msg" => message} | _] = body["errors"]
    assert message =~ "not readonly"
  end

  test "query_context expands a one-part keyspace", %{port: port, username: username} do
    {response, _, _} =
      post(
        port,
        %{
          "statement" => "SELECT COUNT(*) AS n FROM default",
          "query_context" => "default._default._default"
        },
        username: username
      )

    assert {200, _, body} = response
    assert body["results"] == [%{"n" => 4}]
  end

  test "GET with a query string works", %{port: port, username: username} do
    statement = URI.encode_www_form("SELECT RAW name FROM default USE KEYS ['bob']")
    headers = [{"Authorization", basic(username: username)}]
    {response, _, _} = request(port, "GET", "/query/service?statement=#{statement}", headers, "")

    assert {200, _, %{"results" => ["Bob"]}} = response
  end

  test "an unknown path is a 404", %{port: port, username: username} do
    {response, _, _} =
      request(port, "GET", "/nope", [{"Authorization", basic(username: username)}], "")

    assert {404, _, body} = response
    assert body["error"]["kind"] == "not_found"
  end

  test "keep-alive serves two requests on one connection", %{port: port, username: username} do
    {first, socket, rest} = post(port, %{"statement" => "SELECT RAW 1 AS one"}, username: username)
    assert {200, _, %{"results" => [1]}} = first

    headers = [
      {"Content-Type", "application/x-www-form-urlencoded"},
      {"Authorization", basic(username: username)}
    ]

    body = URI.encode_query(%{"statement" => "SELECT RAW 2 AS two"})

    {second, _socket, _rest} = request(port, "POST", "/query/service", headers, body, socket)
    assert {200, _, %{"results" => [2]}} = second
    assert rest == ""
  end

  test "a timeout is parsed from the Couchbase duration syntax" do
    alias CouchCorner.SQLPP.HTTP.Service

    assert Service.parse_duration("500ms") == {:ok, 500}
    assert Service.parse_duration("30s") == {:ok, 30_000}
    assert Service.parse_duration("2m") == {:ok, 120_000}
    assert Service.parse_duration("250") == {:ok, 250}
    assert {:error, %{kind: :invalid_argument}} = Service.parse_duration("soon")
  end
end
