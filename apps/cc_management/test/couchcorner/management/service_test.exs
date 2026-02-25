defmodule CouchCorner.Management.ServiceTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Auth.Users
  alias CouchCorner.Management.Listener
  alias CouchCorner.Storage.{Catalog, Pools}

  @ref :cc_management_test
  @password "hunter2"

  setup_all do
    Application.put_env(:cc_auth, :password_iterations, 1_000)

    case Listener.start_link(ref: @ref, port: 0, ip: {127, 0, 0, 1}) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    admin = unique("admin")
    reader = unique("reader")

    {:ok, _} = Users.create(admin, @password, roles: ["cluster_admin"])
    {:ok, _} = Users.create(reader, @password, roles: ["data_reader"])

    on_exit(fn ->
      Pools.query!(:admin, "DELETE FROM cc_security.users WHERE username = ANY($1)", [
        [admin, reader]
      ])
    end)

    {:ok, port: Listener.port(@ref), admin: admin, reader: reader}
  end

  setup do
    bucket = unique("bucket")
    on_exit(fn -> _ = Catalog.delete_bucket(bucket) end)
    {:ok, bucket: bucket}
  end

  test "the health endpoint answers without authentication and without data", %{port: port} do
    {200, _headers, body} = request(port, "GET", "/couchcorner/v1/health", [], nil, auth: nil)
    assert body["status"] == "ok"
    assert body["version"] =~ ~r/^\d+\.\d+/
    assert Map.keys(body) |> Enum.sort() == ["status", "version"]
  end

  test "an unauthenticated request is refused with a challenge", %{port: port} do
    {status, headers, body} = request(port, "GET", "/pools", [], nil, auth: nil)
    assert status == 401
    assert headers["www-authenticate"] =~ "Basic"
    assert body["errors"]
  end

  test "pools documents describe the cluster and its buckets", %{
    port: port,
    admin: admin,
    bucket: bucket
  } do
    {:ok, _} = Catalog.create_bucket(bucket)

    {200, _headers, pools} = request(port, "GET", "/pools", [], nil, username: admin)
    assert pools["uuid"]
    assert pools["isAdminCreds"] == true
    assert [%{"hostname" => host}] = pools["nodes"]
    assert host =~ ":8091"

    {200, _, default} = request(port, "GET", "/pools/default", [], nil, username: admin)
    assert default["name"] == "default"
    assert bucket in default["bucketNames"]["buckets"]
    assert default["services"]["kv"] == 11_210

    {200, _, terse} =
      request(port, "GET", "/pools/default/terseClusterInfo", [], nil, username: admin)

    assert bucket in terse["bucketNames"]["buckets"]

    {200, _, services} =
      request(port, "GET", "/pools/default/nodeServices", [], nil, username: admin)

    assert [%{"services" => %{"kv" => 11_210, "n1ql" => 8_093}}] = services["nodesExt"]

    {200, _, list} = request(port, "GET", "/pools/default/buckets", [], nil, username: admin)
    names = Enum.map(list, & &1["name"])
    assert bucket in names
  end

  test "bucket configuration carries what an SDK bootstraps from", %{
    port: port,
    admin: admin,
    bucket: bucket
  } do
    {:ok, _} = Catalog.create_bucket(bucket)

    {200, _, config} =
      request(port, "GET", "/pools/default/buckets/#{bucket}", [], nil, username: admin)

    assert config["name"] == bucket
    assert config["bucketType"] == "membase"
    assert config["nodeLocator"] == "vbucket"
    assert "collections" in config["bucketCapabilities"]
    assert [%{"services" => %{"kv" => 11_210}}] = config["nodesExt"]
    assert length(config["vBucketServerMap"]["vBucketMap"]) == 1_024

    assert config["scopeMap"] == [
             %{
               "uid" => "0",
               "name" => "_default",
               "collections" => [%{"uid" => "0", "name" => "_default"}]
             }
           ]

    # The short form some clients use resolves to the same document.
    {200, _, short} = request(port, "GET", "/pools/default/b/#{bucket}", [], nil, username: admin)
    assert short["uuid"] == config["uuid"]

    {404, _, missing} =
      request(port, "GET", "/pools/default/buckets/never_created", [], nil, username: admin)

    assert missing["errors"]
  end

  test "scopes and collections are the manifest, including after creation", %{
    port: port,
    admin: admin,
    bucket: bucket
  } do
    {:ok, _} = Catalog.create_bucket(bucket)

    {200, _, scopes} = scopes(port, admin, bucket)
    initial_uid = String.to_integer(scopes["uid"])
    assert [%{"name" => "_default", "collections" => [%{"name" => "_default"}]}] = scopes["scopes"]

    {200, _, created} =
      request(port, "POST", "/pools/default/buckets/#{bucket}/scopes", [], "name=archive",
        username: admin
      )

    assert String.to_integer(created["uid"]) > 0

    {200, _, collection} =
      request(
        port,
        "POST",
        "/pools/default/buckets/#{bucket}/scopes/archive/collections",
        [],
        "name=orders",
        username: admin
      )

    assert String.to_integer(collection["uid"]) > String.to_integer(created["uid"])

    {200, _, scopes} = scopes(port, admin, bucket)
    assert String.to_integer(scopes["uid"]) > initial_uid
    archive = Enum.find(scopes["scopes"], &(&1["name"] == "archive"))
    assert [%{"uid" => uid, "name" => "orders"}] = archive["collections"]
    assert uid == collection["uid"]

    {200, _, list} =
      request(
        port,
        "GET",
        "/pools/default/buckets/#{bucket}/scopes/archive/collections",
        [],
        nil,
        username: admin
      )

    assert [%{"uid" => uid, "name" => "orders"}] = list["collections"]
    assert uid == collection["uid"]

    {200, _, _} =
      request(
        port,
        "DELETE",
        "/pools/default/buckets/#{bucket}/scopes/archive/collections/orders",
        [],
        "",
        username: admin
      )

    {200, _, scopes} = scopes(port, admin, bucket)
    refute Enum.any?(scopes["scopes"], &(&1["name"] == "archive" and &1["collections"] != []))
  end

  test "a bucket can be created and deleted through the management API", %{
    port: port,
    admin: admin,
    bucket: bucket
  } do
    {202, _, created} =
      request(
        port,
        "POST",
        "/pools/default/buckets",
        [],
        URI.encode_query(%{"name" => bucket, "ramQuotaMB" => "128", "maxTTL" => "60"}),
        username: admin
      )

    assert created["name"] == bucket

    {200, _, config} =
      request(port, "GET", "/pools/default/buckets/#{bucket}", [], nil, username: admin)

    assert config["maxTTL"] == 60

    {200, _, default} = request(port, "GET", "/pools/default", [], nil, username: admin)
    summary = Enum.find(default["buckets"], &(&1["name"] == bucket))
    assert summary["quota"]["ram"] == 128 * 1_048_576

    # A duplicate name is a conflict, not a second bucket.
    {409, _, _} =
      request(port, "POST", "/pools/default/buckets", [], "name=#{bucket}", username: admin)

    {200, _, _} =
      request(port, "DELETE", "/pools/default/buckets/#{bucket}", [], "", username: admin)

    {404, _, _} = request(port, "GET", "/pools/default/buckets/#{bucket}", [], nil, username: admin)
  end

  test "a read-only user can bootstrap but cannot administer", %{
    port: port,
    reader: reader,
    bucket: bucket
  } do
    {:ok, _} = Catalog.create_bucket(bucket)

    {200, _, pools} = request(port, "GET", "/pools", [], nil, username: reader)
    assert pools["isAdminCreds"] == false

    {200, _, _} =
      request(port, "GET", "/pools/default/buckets/#{bucket}", [], nil, username: reader)

    {403, _, _} =
      request(port, "POST", "/pools/default/buckets", [], "name=#{unique("denied")}",
        username: reader
      )

    {403, _, _} =
      request(port, "POST", "/pools/default/buckets/#{bucket}/scopes", [], "name=archive",
        username: reader
      )
  end

  test "a missing bucket name is a bad request and an unknown path is not found", %{
    port: port,
    admin: admin
  } do
    {400, _, body} =
      request(port, "POST", "/pools/default/buckets", [], "ramQuotaMB=128", username: admin)

    assert body["errors"]["Bad Request"] =~ "name"

    {404, _, _} = request(port, "GET", "/pools/default/statistics", [], nil, username: admin)

    {405, _, _} = request(port, "PUT", "/pools/default/buckets", [], "", username: admin)
  end

  test "every endpoint except the challenge requires authentication", %{port: port} do
    for path <- ["/pools/default", "/pools/default/buckets", "/pools/default/nodeServices"] do
      assert {401, _, _} = request(port, "GET", path, [], nil, auth: nil)
    end

    assert {401, _, _} =
             request(port, "POST", "/pools/default/buckets", [], "name=x", auth: nil)
  end

  # -- helpers ------------------------------------------------------------------------------

  defp scopes(port, username, bucket) do
    request(port, "GET", "/pools/default/buckets/#{bucket}/scopes", [], nil, username: username)
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp request(port, method, path, headers, body, opts) do
    body = body || ""

    headers =
      headers ++
        case Keyword.get(opts, :auth, :basic) do
          nil ->
            []

          _ ->
            username = Keyword.fetch!(opts, :username)
            password = Keyword.get(opts, :password, @password)
            [{"Authorization", "Basic " <> Base.encode64("#{username}:#{password}")}]
        end

    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw])

    head = [
      "#{method} #{path} HTTP/1.1\r\n",
      "Host: 127.0.0.1\r\n",
      Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end),
      "Content-Length: #{byte_size(body)}\r\n",
      "Connection: close\r\n\r\n"
    ]

    :ok = :gen_tcp.send(socket, [head, body])
    response = read_response(socket, "")
    :gen_tcp.close(socket)
    response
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
        {body, _leftover} = read_body(socket, rest, length)
        {String.to_integer(status), headers, decode(body)}
    end
  end

  defp read_body(_socket, buffer, length) when byte_size(buffer) >= length do
    {binary_part(buffer, 0, length), binary_part(buffer, length, byte_size(buffer) - length)}
  end

  defp read_body(socket, buffer, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    read_body(socket, buffer <> data, length)
  end

  defp decode(""), do: %{}
  defp decode(body), do: Jason.decode!(body)
end
