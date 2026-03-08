# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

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
    params = URI.decode_query(uri.query || "")
    host = params["host"] || uri.host || "127.0.0.1"

    [
      username: username,
      password: password,
      database: database,
      port: uri.port || 5432
    ]
    |> Keyword.merge(location(host))
    |> Keyword.merge(ssl_options(params, host))
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  # `postgresql:///db?host=/var/run/postgresql` is how libpq spells a Unix socket, and
  # `?host=other.example` is how it overrides the authority. Both are used in practice by
  # deployment tooling, so neither is silently ignored.
  defp location("/" <> _ = directory), do: [socket_dir: directory]
  defp location(host), do: [hostname: host]

  defp credentials(nil), do: {nil, nil}

  defp credentials(userinfo) do
    case String.split(userinfo, ":", parts: 2) do
      [user, pass] -> {URI.decode(user), URI.decode(pass)}
      [user] -> {URI.decode(user), nil}
    end
  end

  # Postgrex verifies the certificate chain by default as soon as TLS is on, which is stricter
  # than libpq's `require` (encrypt, do not verify). The modes below are spelled out so that the
  # name in the URL means what libpq means by it, and so that a verification mode can never
  # quietly become encryption without verification.
  defp ssl_options(params, host) do
    case Map.get(params, "sslmode") do
      # No sslmode given: plaintext, like a bare `psql` with no SSL configured. The default has
      # to stay usable against a server built with `ssl = off`, which is the RHEL and Ubuntu
      # default, so TLS is never attempted implicitly.
      nil ->
        []

      "disable" ->
        [ssl: false]

      "allow" ->
        [ssl: false]

      # libpq would try TLS and fall back to plaintext. Silently falling back is how a
      # connection that was meant to be encrypted ends up unencrypted, so `prefer` is treated
      # as `require`: encrypted, and loud if impossible.
      "prefer" ->
        [ssl: [verify: :verify_none]]

      "require" ->
        [ssl: [verify: :verify_none]]

      "verify-ca" ->
        [
          ssl:
            [verify: :verify_peer, cacertfile: root_certificate!(params, "verify-ca")] ++
              no_hostname_check()
        ]

      "verify-full" ->
        # The name that has to match the certificate is the one the connection is opened to,
        # which is the authority unless `?host=` replaced it. Without this the mode would verify
        # the chain but not the hostname, which is `verify-ca` wearing a stronger name.
        [
          ssl: [
            verify: :verify_peer,
            cacertfile: root_certificate!(params, "verify-full"),
            server_name_indication: String.to_charlist(host)
          ]
        ]

      other ->
        raise ArgumentError, "unsupported sslmode: #{inspect(other)}"
    end
  end

  # `verify-ca` checks the chain and not the name. Erlang verifies the peer hostname whenever
  # `verify_peer` is set together with a server name, so the matcher is replaced with one that
  # accepts any name. The chain is still verified; that is the difference between the two modes.
  defp no_hostname_check do
    [customize_hostname_check: [match_fun: fn _reference, _presented -> true end]]
  end

  defp root_certificate!(params, mode) do
    case params["sslrootcert"] do
      nil ->
        raise ArgumentError, "sslmode=#{mode} requires sslrootcert=/path/to/ca.pem"

      path ->
        path
    end
  end
end
