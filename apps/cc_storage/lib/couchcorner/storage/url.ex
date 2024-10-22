defmodule CouchCorner.Storage.URL do
  @moduledoc """
  Parse a PostgreSQL URL into Postgrex connection options.

  Postgrex does not parse URLs itself (0.21 removed `:url`), and relying on a driver option for
  something as deployment-critical as connection configuration is fragile. The accepted forms are
  the ones PostgreSQL tooling emits:

      postgres://user:password@host:5432/database?sslmode=require
      postgresql://user@/database?host=/var/run/postgresql

  `sslmode` is mapped explicitly: `disable` turns TLS off, `require` enables TLS without
  verification (matching libpq), `verify-ca`/`verify-full` require a CA file via
  `sslrootcert`.
  """

  @doc "Parse a connection URL into Postgrex options."
  @spec parse(String.t()) :: keyword()
  def parse(url) when is_binary(url) do
    uri = URI.parse(url)

    unless uri.scheme in ["postgres", "postgresql"] do
      raise ArgumentError, "unsupported database URL scheme: #{inspect(uri.scheme)}"
    end

    database = String.trim_leading(uri.path || "", "/")

    if database == "" do
      raise ArgumentError, "database URL has no database name"
    end

    {username, password} = credentials(uri.userinfo)

    [
      username: username,
      password: password,
      database: database,
      hostname: uri.host || "127.0.0.1",
      port: uri.port || 5432
    ]
    |> merge_query(uri.query)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp credentials(nil), do: {nil, nil}

  defp credentials(userinfo) do
    case String.split(userinfo, ":", parts: 2) do
      [user, pass] -> {URI.decode(user), URI.decode(pass)}
      [user] -> {URI.decode(user), nil}
    end
  end

  defp merge_query(opts, nil), do: opts

  defp merge_query(opts, query) do
    params = URI.decode_query(query)
    ssl = ssl_options(params)
    Keyword.merge(opts, ssl)
  end

  defp ssl_options(params) do
    case Map.get(params, "sslmode", "prefer") do
      "disable" ->
        [ssl: false]

      "allow" ->
        [ssl: false]

      "prefer" ->
        []

      "require" ->
        [ssl: true]

      "verify-ca" ->
        [ssl: true, ssl_opts: [verify: :verify_peer, cacertfile: params["sslrootcert"]]]

      "verify-full" ->
        [
          ssl: true,
          ssl_opts: [
            verify: :verify_peer,
            cacertfile: params["sslrootcert"],
            server_name_indication: params["host"]
          ]
        ]

      other ->
        raise ArgumentError, "unsupported sslmode: #{inspect(other)}"
    end
  end
end
