defmodule CouchCorner.Core.ConfigTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Core.Config

  test "defaults are complete and type-correct" do
    defaults = Config.defaults()

    assert defaults["server"]["kv"]["port"] == 11_207
    assert defaults["postgres"]["pools"]["kv"] == 32
    assert defaults["storage"]["initial_partitions"] == 16
    assert defaults["compatibility"]["durability_profile"] == :single_primary
    assert Config.get(defaults, "server.management.metrics_port") == 9_090
  end

  test "unknown keys are rejected, not ignored" do
    assert {:error, errors} = Config.load(%{"server" => %{"kv" => %{"prot" => 11210}}})
    assert Enum.any?(errors, &(&1.path == "server.kv.prot"))
  end

  test "wrong types are rejected" do
    assert {:error, errors} = Config.load(%{"server" => %{"kv" => %{"port" => "not a port"}}})
    assert [%{path: "server.kv.port"}] = errors
  end

  test "environment overrides use double underscore paths and are coerced" do
    config =
      Config.from_env!(%{
        "CC_SERVER__KV__PORT" => "12000",
        "CC_SERVER__ALLOW_PLAINTEXT" => "true",
        "CC_COMPATIBILITY__DURABILITY_PROFILE" => "synchronous-standby"
      })

    assert config["server"]["kv"]["port"] == 12_000
    assert config["server"]["allow_plaintext"] == true
    assert config["compatibility"]["durability_profile"] == :synchronous_standby
  end

  test "production requires TLS and a database url" do
    config = Config.defaults()
    errors = Config.production_errors(config, %{})
    assert Enum.any?(errors, &String.contains?(&1.message, "tls_certfile"))
    assert Enum.any?(errors, &String.contains?(&1.message, "DATABASE_URL"))

    errors = Config.production_errors(config, %{"DATABASE_URL" => "postgres://localhost/db"})
    refute Enum.any?(errors, &String.contains?(&1.message, "DATABASE_URL"))
  end

  test "yaml file round trip" do
    path = Path.join(System.tmp_dir!(), "cc-config-#{System.unique_integer([:positive])}.yaml")

    File.write!(path, """
    server:
      node_name: node-a
      kv:
        port: 11211
    compatibility:
      durability_profile: synchronous_standby
    """)

    on_exit(fn -> File.rm(path) end)

    assert {:ok, config} = Config.load_file(path)
    assert config["server"]["node_name"] == "node-a"
    assert config["server"]["kv"]["port"] == 11_211
    assert config["compatibility"]["durability_profile"] == :synchronous_standby
  end

  test "an enumerated environment value must be one of the allowed atoms" do
    System.put_env("CC_LOG_LEVEL", "warning")
    on_exit(fn -> System.delete_env("CC_LOG_LEVEL") end)

    assert Config.env_enum("CC_LOG_LEVEL", [:debug, :info, :warning], :info) == :warning
    assert Config.env_enum("CC_LOG_LEVEL_UNSET", [:debug, :info], :info) == :info

    System.put_env("CC_LOG_LEVEL", "verbose")

    assert_raise ArgumentError, ~r/must be one of debug, info, warning/, fn ->
      Config.env_enum("CC_LOG_LEVEL", [:debug, :info, :warning], :info)
    end
  end
end
