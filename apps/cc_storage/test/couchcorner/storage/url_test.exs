defmodule CouchCorner.Storage.URLTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Storage.URL

  test "the plain form yields the connection options Postgrex needs" do
    assert URL.parse("postgres://user:secret@db.example:6543/couchcorner") == [
             username: "user",
             password: "secret",
             database: "couchcorner",
             port: 6543,
             hostname: "db.example"
           ]
  end

  test "percent-encoded credentials are decoded once" do
    options = URL.parse("postgres://user%40corp:p%40ss%2Fword@db.example/couchcorner")

    assert options[:username] == "user@corp"
    assert options[:password] == "p@ss/word"
  end

  test "a missing password is nil rather than an empty string" do
    options = URL.parse("postgres://user@db.example/couchcorner")

    assert options[:username] == "user"
    refute Keyword.has_key?(options, :password)
  end

  test "the default port and host match libpq" do
    options = URL.parse("postgresql://user@/couchcorner")

    assert options[:hostname] == "127.0.0.1"
    assert options[:port] == 5432
  end

  test "sslmode is mapped the way libpq describes it" do
    assert URL.parse("postgres://db.example/couchcorner?sslmode=disable")[:ssl] == false
    assert URL.parse("postgres://db.example/couchcorner?sslmode=allow")[:ssl] == false
    refute Keyword.has_key?(URL.parse("postgres://db.example/couchcorner"), :ssl)

    assert URL.parse("postgres://db.example/couchcorner?sslmode=require")[:ssl] == [
             verify: :verify_none
           ]

    # `prefer` does not fall back to plaintext, because a silent fallback is how a connection
    # meant to be encrypted ends up unencrypted.
    assert URL.parse("postgres://db.example/couchcorner?sslmode=prefer")[:ssl] ==
             [verify: :verify_none]
  end

  test "verify-ca checks the chain with the CA file it was given" do
    options =
      URL.parse("postgres://db.example/couchcorner?sslmode=verify-ca&sslrootcert=/etc/ssl/ca.pem")

    assert options[:ssl][:verify] == :verify_peer
    assert options[:ssl][:cacertfile] == "/etc/ssl/ca.pem"
    refute Keyword.has_key?(options[:ssl], :server_name_indication)
  end

  test "verify-full verifies the hostname it connects to, not an empty one" do
    options =
      URL.parse("postgres://db.example/couchcorner?sslmode=verify-full&sslrootcert=/etc/ssl/ca.pem")

    assert options[:ssl][:server_name_indication] == ~c"db.example"
    assert options[:ssl][:cacertfile] == "/etc/ssl/ca.pem"
  end

  test "verify-full follows a host override" do
    options =
      URL.parse(
        "postgres://ignored.example/couchcorner?host=real.example&sslmode=verify-full" <>
          "&sslrootcert=/etc/ssl/ca.pem"
      )

    assert options[:hostname] == "real.example"
    assert options[:ssl][:server_name_indication] == ~c"real.example"
  end

  test "a Unix socket directory is a socket directory, not a hostname" do
    options = URL.parse("postgresql://couchcorner@/couchcorner?host=/var/run/postgresql")

    assert options[:socket_dir] == "/var/run/postgresql"
    refute Keyword.has_key?(options, :hostname)
  end

  test "an unsupported scheme is refused by name" do
    assert_raise ArgumentError, ~r/unsupported database URL scheme: "mysql"/, fn ->
      URL.parse("mysql://db.example/couchcorner")
    end
  end

  test "a URL with no database name is refused" do
    assert_raise ArgumentError, ~r/no database name/, fn ->
      URL.parse("postgres://db.example")
    end
  end

  test "a verification mode without a CA file is refused" do
    assert_raise ArgumentError, ~r/sslmode=verify-full requires sslrootcert/, fn ->
      URL.parse("postgres://db.example/couchcorner?sslmode=verify-full")
    end
  end

  test "an unknown sslmode is refused instead of downgraded" do
    assert_raise ArgumentError, ~r/unsupported sslmode: "maybe"/, fn ->
      URL.parse("postgres://db.example/couchcorner?sslmode=maybe")
    end
  end
end
