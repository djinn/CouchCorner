# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Management.Service do
  @moduledoc """
  The management endpoints an SDK uses to bootstrap, plus bucket, scope and collection
  administration.

  Bootstrap is the reason this module exists. An SDK fetches `GET /pools`, then
  `GET /pools/default` (or `terseClusterInfo`), then the bucket configuration, and reads the
  service ports out of `nodesExt`. Those documents come from `CouchCorner.Topology`, which is
  also what `GET_CLUSTER_CONFIG` serves, so the two paths cannot disagree.

  Responses use the Couchbase shapes: bucket configuration carries `vBucketServerMap`,
  `nodesExt` and `scopeMap`; the scopes endpoint returns the manifest UID and scope/collection
  UIDs as strings. UIDs are strings because the protocol transports them as decimal strings and
  clients compare them as strings.

  Errors use `{"errors": {...}}`. Status codes follow the error catalogue: unknown bucket is
  `404`, a duplicate name is `409`, a missing required parameter is `400`, and a caller without
  the required role is `403` (not `404`, which would suggest the resource is absent).
  """

  alias CouchCorner.Auth.{Roles, Users}
  alias CouchCorner.Core.{Error, HTTP}
  alias CouchCorner.Storage.Catalog
  alias CouchCorner.Topology

  @doc """
  Handle one parsed HTTP request.

  `/couchcorner/v1/health` is deliberately unauthenticated and returns nothing about the data:
  orchestrators and load balancers need a readiness signal that does not require a credential,
  and a probe that carries one is a credential in `/proc` on every node. It reports the database
  reachability, because a gateway that cannot reach PostgreSQL is not ready even though its
  listener is up.
  """
  @spec handle(HTTP.Request.t(), keyword()) ::
          {non_neg_integer(), [{String.t(), String.t()}], iodata()}
  def handle(%HTTP.Request{method: "GET", path: path}, _opts)
      when path in ["/couchcorner/v1/health", "/couchcorner/v1/health/"] do
    health()
  end

  def handle(request, _opts) do
    with {:ok, user} <- authenticate(request) do
      route(request, user)
    else
      {:error, error} -> error_response(error)
    end
  end

  defp health do
    case CouchCorner.Storage.Pools.query(:admin, "SELECT 1", [], timeout: 1_000) do
      {:ok, _} ->
        json(200, %{"status" => "ok", "version" => Topology.Node.version()})

      {:error, _} ->
        json(503, %{"status" => "degraded", "version" => Topology.Node.version()})
    end
  end

  @doc "The `WWW-Authenticate` challenge for an unauthenticated request."
  @spec challenge() :: [{String.t(), String.t()}]
  def challenge, do: [{"WWW-Authenticate", "Basic realm=\"Couchbase\""}]

  # -- routing -----------------------------------------------------------------------------

  defp route(%HTTP.Request{method: "GET", path: path}, user) do
    case segments(path) do
      ["pools"] ->
        json(200, Map.put(Topology.pools_json(), "isAdminCreds", admin?(user)))

      ["pools", "default"] ->
        json(200, Topology.pools_default_json())

      ["pools", "default", "terseClusterInfo"] ->
        json(200, terse_cluster_info())

      ["pools", "default", "nodeServices"] ->
        json(200, node_services())

      ["pools", "default", "buckets"] ->
        buckets()

      ["pools", "default", "buckets", name] ->
        bucket_config(name)

      ["pools", "default", "b", name] ->
        bucket_config(name)

      ["pools", "default", "buckets", name, "scopes"] ->
        scopes(name)

      ["pools", "default", "buckets", name, "scopes", scope, "collections"] ->
        collections(name, scope)

      _ ->
        not_found()
    end
  end

  defp route(%HTTP.Request{method: "POST", path: path} = request, user) do
    params = parameters(request)

    case segments(path) do
      ["pools", "default", "buckets"] ->
        create_bucket(params, user)

      ["pools", "default", "buckets", name, "scopes"] ->
        create_scope(name, params, user)

      ["pools", "default", "buckets", name, "scopes", scope, "collections"] ->
        create_collection(name, scope, params, user)

      _ ->
        not_found()
    end
  end

  defp route(%HTTP.Request{method: "DELETE", path: path}, user) do
    case segments(path) do
      ["pools", "default", "buckets", name] ->
        delete_bucket(name, user)

      ["pools", "default", "buckets", name, "scopes", scope, "collections", collection] ->
        delete_collection(name, scope, collection, user)

      _ ->
        not_found()
    end
  end

  defp route(_request, _user) do
    {405, [{"Content-Type", "application/json"}, {"Allow", "GET, POST, DELETE"}],
     Jason.encode!(%{"errors" => %{"Method Not Allowed" => "Unsupported method"}})}
  end

  # -- bootstrap ---------------------------------------------------------------------------

  defp terse_cluster_info do
    %{
      "nodes" => [
        CouchCorner.Topology.Node.local() |> CouchCorner.Topology.Node.to_management_json()
      ],
      "bucketNames" => %{"buckets" => bucket_names()},
      "rev" => CouchCorner.Topology.Cache.revision()
    }
  end

  defp node_services do
    node = CouchCorner.Topology.Node.local()

    %{
      "rev" => CouchCorner.Topology.Cache.revision(),
      "nodesExt" => [CouchCorner.Topology.Node.to_nodes_ext_json(node)]
    }
  end

  defp buckets do
    case Catalog.list_buckets(:kv) do
      {:ok, buckets} ->
        json(200, Enum.map(buckets, &Topology.bucket_summary/1))

      {:error, error} ->
        error_response(error)
    end
  end

  defp bucket_names do
    case Catalog.list_buckets(:kv) do
      {:ok, buckets} -> Enum.map(buckets, & &1.name)
      _ -> []
    end
  end

  defp bucket_config(name) do
    case Topology.bucket_config(name) do
      {:ok, config} -> json(200, config)
      {:error, error} -> error_response(error)
    end
  end

  defp scopes(name) do
    with {:ok, manifest} <- Topology.manifest_json(name) do
      json(200, %{
        "uid" => manifest["uid"],
        "scopes" =>
          Enum.map(manifest["scopes"], fn scope ->
            Map.put(scope, "collections", scope["collections"])
          end)
      })
    else
      {:error, error} -> error_response(error)
    end
  end

  defp collections(name, scope_name) do
    with {:ok, manifest} <- Topology.manifest_json(name),
         %{"collections" => collections} <- find_scope(manifest, scope_name) do
      json(200, %{"uid" => manifest["uid"], "collections" => collections})
    else
      {:error, error} -> error_response(error)
      nil -> not_found()
    end
  end

  defp find_scope(manifest, name) do
    Enum.find(manifest["scopes"], fn scope -> scope["name"] == name end)
  end

  # -- administration ----------------------------------------------------------------------

  defp create_bucket(params, user) do
    with :ok <- require_admin(user, :cluster_admin),
         {:ok, name} <- required(params, "name"),
         {:ok, quota} <- quota(params),
         :ok <- valid_bucket_name(name) do
      case Catalog.create_bucket(name, max_ttl_seconds: ttl(params), quota_bytes: quota) do
        {:ok, bucket} ->
          Topology.invalidate(name)
          json(202, %{"name" => bucket.name, "uuid" => Topology.bucket_uuid(bucket.id)})

        {:error, error} ->
          error_response(error)
      end
    else
      {:error, %Error{} = error} -> error_response(error)
      {:error, reason} -> bad_request(reason)
    end
  end

  defp delete_bucket(name, user) do
    with :ok <- require_admin(user, :cluster_admin) do
      case Catalog.delete_bucket(name) do
        :ok ->
          Topology.invalidate(name)
          json(200, %{})

        {:error, error} ->
          error_response(error)
      end
    else
      {:error, error} -> error_response(error)
    end
  end

  defp create_scope(bucket, params, user) do
    with :ok <- require_admin(user, :bucket_admin),
         {:ok, name} <- required(params, "name") do
      case Catalog.create_scope(bucket, name) do
        {:ok, scope} ->
          Topology.invalidate(bucket)
          json(200, %{"uid" => Integer.to_string(scope.protocol_uid), "name" => name})

        {:error, error} ->
          error_response(error)
      end
    else
      {:error, %Error{} = error} -> error_response(error)
      {:error, reason} -> bad_request(reason)
    end
  end

  defp create_collection(bucket, scope, params, user) do
    with :ok <- require_admin(user, :collection_admin),
         {:ok, name} <- required(params, "name") do
      options = [max_ttl_seconds: ttl(params, nil)]

      case Catalog.create_collection(bucket, scope, name, options) do
        {:ok, collection} ->
          Topology.invalidate(bucket)
          json(200, %{"uid" => Integer.to_string(collection.protocol_uid), "name" => name})

        {:error, error} ->
          error_response(error)
      end
    else
      {:error, %Error{} = error} -> error_response(error)
      {:error, reason} -> bad_request(reason)
    end
  end

  defp delete_collection(bucket, scope, collection, user) do
    with :ok <- require_admin(user, :collection_admin) do
      case Catalog.delete_collection(bucket, scope, collection) do
        :ok ->
          Topology.invalidate(bucket)
          json(200, %{})

        {:error, error} ->
          error_response(error)
      end
    else
      {:error, error} -> error_response(error)
    end
  end

  defp require_admin(user, action) do
    case Roles.check_admin(user, action) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp required(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "#{key} is required"}
    end
  end

  # The SDK sends a quota in megabytes; the catalog stores bytes. Zero or absent means "the
  # deployment default", which is represented as NULL rather than as a fabricated number.
  defp quota(params) do
    case Map.get(params, "ramQuotaMB") do
      nil ->
        {:ok, nil}

      value ->
        case Integer.parse(value) do
          {megabytes, ""} when megabytes > 0 -> {:ok, megabytes * 1_048_576}
          _ -> {:error, "ramQuotaMB must be a positive integer"}
        end
    end
  end

  defp ttl(params, default \\ 0) do
    case Map.get(params, "maxTTL") do
      nil ->
        default

      value ->
        case Integer.parse(value) do
          {seconds, ""} when seconds >= 0 -> seconds
          _ -> default
        end
    end
  end

  defp valid_bucket_name(name) do
    if Regex.match?(~r/^[A-Za-z0-9._%-]{1,100}$/, name) do
      :ok
    else
      {:error, "Bucket name contains invalid characters"}
    end
  end

  # -- request and response -----------------------------------------------------------------

  defp parameters(%HTTP.Request{} = request) do
    query = HTTP.parse_query_string(request.query_string)
    body = HTTP.parse_query_string(request.body || "")
    Map.merge(query, body)
  end

  defp segments(path) do
    path
    |> String.trim("/")
    |> String.split("/", trim: true)
    |> Enum.map(&URI.decode/1)
  end

  defp json(status, body) do
    {status, [{"Content-Type", "application/json"}], Jason.encode!(body)}
  end

  defp not_found do
    {404, [{"Content-Type", "application/json"}],
     Jason.encode!(%{"errors" => %{"Not Found" => "No such endpoint"}})}
  end

  defp bad_request(message) do
    {400, [{"Content-Type", "application/json"}],
     Jason.encode!(%{"errors" => %{"Bad Request" => message}})}
  end

  defp error_response(%Error{} = error) do
    {error.http_status, [{"Content-Type", "application/json"}],
     Jason.encode!(%{"errors" => error_map(error)})}
  end

  defp error_map(error) do
    case Error.to_http_map(error) do
      %{"error" => value} -> %{title(error) => value}
      other -> other
    end
  end

  defp title(%Error{kind: :auth_failure}), do: "Unauthorized"
  defp title(%Error{kind: :auth_required}), do: "Unauthorized"
  defp title(%Error{kind: :forbidden}), do: "Forbidden"
  defp title(%Error{kind: :no_bucket}), do: "Not Found"
  defp title(%Error{kind: :conflict}), do: "Conflict"

  defp title(%Error{kind: kind}) when kind in [:invalid_argument, :invalid_config],
    do: "Bad Request"

  defp title(_error), do: "Error"

  # -- authentication ------------------------------------------------------------------------

  defp authenticate(request) do
    case Map.get(request.headers, "authorization") do
      "Basic " <> encoded ->
        with {:ok, decoded} <- Base.decode64(encoded),
             [username, password] <- String.split(decoded, ":", parts: 2),
             {:ok, user} <- Users.authenticate(username, password, remote: remote(request)) do
          {:ok, user}
        else
          _ ->
            {:error, Error.new(:auth_failure, message: "Authentication failure", http_status: 401)}
        end

      _ ->
        {:error, Error.new(:auth_required)}
    end
  end

  defp remote(request), do: Map.get(request.headers, "x-forwarded-for")

  defp admin?(user) do
    roles = Map.get(user, :roles, []) |> List.wrap()
    Enum.any?(roles, fn role -> role in ["cluster_admin", "bucket_admin"] end)
  end
end
