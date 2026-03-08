# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Config do
  @moduledoc """
  Configuration schema, loader and validator.

  Rules:

    * every key is declared; unknown keys are a startup error, never ignored;
    * every value is type checked against its declaration;
    * environment overrides use `CC_` and `__` as the path separator
      (`CC_SERVER__KV__PORT=11210`);
    * production refuses to start without TLS or with plaintext enabled.

  The schema is the single description of the configuration. `docs/operations.md` renders the
  documented example from this module, and `CouchCorner.Core.ConfigTest` asserts every key in
  the schema is reachable from defaults and overridable from the environment.
  """

  @schema %{
    "server" => %{
      type: :map,
      fields: %{
        "node_name" => %{type: :string, default: "couchcorner-1", min_length: 1},
        "advertised_host" => %{type: :string, default: "127.0.0.1", min_length: 1},
        "allow_plaintext" => %{type: :boolean, default: false},
        "shutdown_grace_ms" => %{type: :integer, default: 15_000, min: 0},
        "kv" => %{
          type: :map,
          fields: %{
            "port" => %{type: :integer, default: 11_207, min: 1, max: 65_535},
            "plaintext_port" => %{type: :integer, default: 11_210, min: 0, max: 65_535},
            "tls" => %{type: :boolean, default: true},
            "max_connections" => %{type: :integer, default: 10_000, min: 1},
            "max_inflight_per_connection" => %{type: :integer, default: 128, min: 1, max: 4096},
            "max_frame_bytes" => %{type: :integer, default: 33_554_432, min: 1024},
            "tls_certfile" => %{type: :string_or_nil, default: nil},
            "tls_keyfile" => %{type: :string_or_nil, default: nil}
          }
        },
        "query" => %{
          type: :map,
          fields: %{
            "port" => %{type: :integer, default: 18_093, min: 1, max: 65_535},
            "plaintext_port" => %{type: :integer, default: 8_093, min: 0, max: 65_535},
            "tls" => %{type: :boolean, default: true},
            "max_concurrent_queries" => %{type: :integer, default: 64, min: 1, max: 4096},
            "default_timeout_ms" => %{type: :integer, default: 75_000, min: 1},
            "prepared_cache_size" => %{type: :integer, default: 1_000, min: 0}
          }
        },
        "management" => %{
          type: :map,
          fields: %{
            "port" => %{type: :integer, default: 18_091, min: 1, max: 65_535},
            "plaintext_port" => %{type: :integer, default: 8_091, min: 0, max: 65_535},
            "tls" => %{type: :boolean, default: true},
            "metrics_port" => %{type: :integer, default: 9_090, min: 1, max: 65_535}
          }
        }
      }
    },
    "postgres" => %{
      type: :map,
      fields: %{
        "url_env" => %{type: :string, default: "DATABASE_URL"},
        "pools" => %{
          type: :map,
          fields: %{
            "kv" => %{type: :integer, default: 32, min: 1},
            "query" => %{type: :integer, default: 16, min: 1},
            "admin" => %{type: :integer, default: 4, min: 1},
            "migration" => %{type: :integer, default: 8, min: 1}
          }
        }
      }
    },
    "storage" => %{
      type: :map,
      fields: %{
        "initial_partitions" => %{type: :integer, default: 16, min: 1, max: 256},
        "cas_block_size" => %{type: :integer, default: 10_000, min: 1, max: 1_000_000},
        "document_representation" => %{
          type: :enum,
          values: [:raw_and_jsonb, :raw_only],
          default: :raw_and_jsonb
        }
      }
    },
    "maintenance" => %{
      type: :map,
      fields: %{
        "expiration" => %{
          type: :map,
          fields: %{
            "enabled" => %{type: :boolean, default: true},
            "batch_size" => %{type: :integer, default: 1_000, min: 1, max: 100_000},
            "interval_ms" => %{type: :integer, default: 5_000, min: 100},
            "max_batches_per_tick" => %{type: :integer, default: 10, min: 1}
          }
        },
        "index_worker" => %{
          type: :map,
          fields: %{
            "enabled" => %{type: :boolean, default: true},
            "interval_ms" => %{type: :integer, default: 15_000, min: 100}
          }
        }
      }
    },
    "compatibility" => %{
      type: :map,
      fields: %{
        "reference_profile" => %{type: :string, default: "couchbase-7.6"},
        "durability_profile" => %{
          type: :enum,
          values: [:single_primary, :synchronous_standby, :none],
          default: :single_primary
        },
        "unsupported_operation_policy" => %{
          type: :enum,
          values: [:reject, :warn],
          default: :reject
        }
      }
    },
    "telemetry" => %{
      type: :map,
      fields: %{
        "enabled" => %{type: :boolean, default: true},
        "prometheus" => %{
          type: :map,
          fields: %{
            "enabled" => %{type: :boolean, default: true},
            "path" => %{type: :string, default: "/metrics"}
          }
        }
      }
    }
  }

  @type config :: map()
  @type error :: %{path: String.t(), message: String.t()}

  @doc "The declared schema."
  @spec schema() :: map()
  def schema, do: @schema

  @doc "A fully populated default configuration."
  @spec defaults() :: config()
  def defaults, do: materialise(%{type: :map, fields: @schema})

  defp materialise(%{type: :map, fields: fields}) do
    Map.new(fields, fn {key, spec} -> {key, materialise(spec)} end)
  end

  defp materialise(%{default: default}), do: default

  @doc """
  Load configuration from a YAML file. Returns a validated map or a list of errors.
  """
  @spec load_file(Path.t()) :: {:ok, config()} | {:error, [error()]}
  def load_file(path) when is_binary(path) do
    with {:ok, raw} <- read_yaml(path) do
      load(raw)
    end
  end

  @doc "Validate a raw (string-keyed) configuration map, filling defaults."
  @spec load(map()) :: {:ok, config()} | {:error, [error()]}
  def load(raw) when is_map(raw) do
    {config, errors} = validate_map(raw, %{type: :map, fields: @schema}, "")
    if errors == [], do: {:ok, config}, else: {:error, Enum.reverse(errors)}
  end

  @doc """
  Build configuration from the environment: an optional `CC_CONFIG_FILE`, then `CC_*`
  overrides, then validation.
  """
  @spec from_env(map()) :: {:ok, config()} | {:error, [error()]}
  def from_env(env \\ System.get_env()) when is_map(env) do
    base =
      case Map.get(env, "CC_CONFIG_FILE") do
        nil -> %{}
        "" -> %{}
        path -> if File.exists?(path), do: elem!(read_yaml(path), path), else: %{}
      end

    overrides = env_overrides(env)
    load(deep_merge(base, overrides))
  end

  defp elem!({:ok, raw}, _path), do: raw

  defp elem!({:error, errors}, path),
    do: raise(ArgumentError, "cannot read #{path}: #{inspect(errors)}")

  @doc "Raise on invalid configuration. Used at boot."
  @spec from_env!(map()) :: config()
  def from_env!(env \\ System.get_env()) do
    case from_env(env) do
      {:ok, config} -> config
      {:error, errors} -> raise ArgumentError, format_errors(errors)
    end
  end

  @doc "Human-readable error list."
  @spec format_errors([error()]) :: String.t()
  def format_errors(errors) do
    "invalid configuration:\n" <>
      Enum.map_join(errors, "\n", fn %{path: path, message: message} ->
        "  #{path}: #{message}"
      end)
  end

  @doc "Read an integer from the environment, falling back to `default`."
  @spec env_int(String.t(), integer()) :: integer()
  def env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      value -> String.to_integer(value)
    end
  end

  @doc "Read a boolean from the environment using the usual truthy spellings."
  @spec env_bool(String.t(), boolean()) :: boolean()
  def env_bool(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      value -> value in ["1", "true", "TRUE", "yes", "on"]
    end
  end

  @doc """
  Read one of a fixed set of atoms from the environment.

  Used for values that must not be turned into atoms from arbitrary input, such as the log
  level. An unrecognised value raises instead of silently falling back: a deployment that
  asked for `warning` and got `info` believes it is quieter than it is.
  """
  @spec env_enum(String.t(), [atom()], atom()) :: atom()
  def env_enum(name, allowed, default) do
    case System.get_env(name) do
      nil ->
        default

      "" ->
        default

      value ->
        case Enum.find(allowed, fn atom -> Atom.to_string(atom) == value end) do
          nil ->
            raise ArgumentError,
                  "#{name} must be one of #{Enum.map_join(allowed, ", ", &Atom.to_string/1)}, " <>
                    "got: #{inspect(value)}"

          atom ->
            atom
        end
    end
  end

  @doc "Read a dotted path from a configuration map."
  @spec get(config(), String.t(), term()) :: term()
  def get(config, path, default \\ nil) do
    path
    |> String.split(".")
    |> Enum.reduce_while(config, fn key, acc ->
      case acc do
        %{^key => value} -> {:cont, value}
        _ -> {:halt, default}
      end
    end)
  end

  @doc """
  Production guard rails. Called by the release application after configuration is loaded.
  """
  @spec production_errors(config(), map()) :: [error()]
  def production_errors(config, env \\ System.get_env()) do
    allow_plaintext = get(config, "server.allow_plaintext", false)
    kv_tls = get(config, "server.kv.tls", true)
    query_tls = get(config, "server.query.tls", true)
    mgmt_tls = get(config, "server.management.tls", true)
    url_var = get(config, "postgres.url_env", "DATABASE_URL")

    []
    |> maybe("server.allow_plaintext must be false in production", allow_plaintext)
    |> maybe("server.kv.tls must be true in production", not kv_tls)
    |> maybe("server.query.tls must be true in production", not query_tls)
    |> maybe("server.management.tls must be true in production", not mgmt_tls)
    |> maybe(
      "server.kv.tls_certfile is required when TLS is enabled",
      kv_tls and is_nil(get(config, "server.kv.tls_certfile"))
    )
    |> maybe(
      "server.kv.tls_keyfile is required when TLS is enabled",
      kv_tls and is_nil(get(config, "server.kv.tls_keyfile"))
    )
    |> maybe("#{url_var} is not set", is_nil(Map.get(env, url_var)))
  end

  defp maybe(errors, message, true), do: [%{path: "production", message: message} | errors]
  defp maybe(errors, _message, false), do: errors

  # -- validation ------------------------------------------------------------

  defp validate_map(raw, spec, path) when is_map(raw) do
    fields = spec.fields
    known = Map.keys(fields)

    unknown_errors =
      raw
      |> Map.keys()
      |> Enum.reject(&(&1 in known))
      |> Enum.map(&%{path: join(path, &1), message: "unknown configuration key"})

    {values, errors} =
      Enum.reduce(fields, {%{}, []}, fn {key, field_spec}, {acc, errs} ->
        child_path = join(path, key)

        case Map.fetch(raw, key) do
          :error ->
            {Map.put(acc, key, materialise(field_spec)), errs}

          {:ok, value} ->
            case validate_value(value, field_spec, child_path) do
              {:ok, validated} -> {Map.put(acc, key, validated), errs}
              {:error, more} -> {acc, more ++ errs}
            end
        end
      end)

    {values, unknown_errors ++ errors}
  end

  defp validate_value(value, %{type: :map, fields: _} = spec, path) when is_map(value) do
    case validate_map(value, spec, path) do
      {validated, []} -> {:ok, validated}
      {_validated, errors} -> {:error, errors}
    end
  end

  defp validate_value(value, %{type: :map}, path),
    do: {:error, [%{path: path, message: "expected a mapping, got #{type_name(value)}"}]}

  defp validate_value(value, %{type: :string} = spec, path) when is_binary(value) do
    if byte_size(value) < Map.get(spec, :min_length, 0),
      do: {:error, [%{path: path, message: "must not be empty"}]},
      else: {:ok, value}
  end

  defp validate_value(value, %{type: :string_or_nil}, _path), do: {:ok, value}

  defp validate_value(nil, %{type: :string_or_nil}, _path), do: {:ok, nil}

  defp validate_value(value, %{type: :integer} = spec, path) do
    cond do
      not is_integer(value) ->
        {:error, [%{path: path, message: "expected an integer, got #{type_name(value)}"}]}

      Map.has_key?(spec, :min) and value < spec.min ->
        {:error, [%{path: path, message: "must be >= #{spec.min}"}]}

      Map.has_key?(spec, :max) and value > spec.max ->
        {:error, [%{path: path, message: "must be <= #{spec.max}"}]}

      true ->
        {:ok, value}
    end
  end

  defp validate_value(value, %{type: :boolean}, _path) when is_boolean(value), do: {:ok, value}

  defp validate_value(value, %{type: :enum, values: values}, path) do
    normalised = normalise_enum(value)

    if normalised in values,
      do: {:ok, normalised},
      else: {:error, [%{path: path, message: "must be one of #{inspect(values)}"}]}
  end

  defp validate_value(value, spec, path) do
    {:error, [%{path: path, message: "expected #{spec.type}, got #{type_name(value)}"}]}
  end

  defp normalise_enum(value) when is_atom(value), do: value

  defp normalise_enum(value) when is_binary(value) do
    value
    |> String.replace("-", "_")
    |> String.to_existing_atom()
  rescue
    ArgumentError -> value
  end

  defp normalise_enum(value), do: value

  defp type_name(value) when is_binary(value), do: "string"
  defp type_name(value) when is_integer(value), do: "integer"
  defp type_name(value) when is_boolean(value), do: "boolean"
  defp type_name(value) when is_map(value), do: "mapping"
  defp type_name(value) when is_list(value), do: "list"
  defp type_name(nil), do: "null"
  defp type_name(_), do: "value"

  defp join("", key), do: key
  defp join(path, key), do: path <> "." <> key

  # -- environment -----------------------------------------------------------

  defp env_overrides(env) do
    env
    |> Enum.filter(fn {key, _} -> String.starts_with?(key, "CC_") end)
    |> Enum.reject(fn {key, _} -> key == "CC_CONFIG_FILE" end)
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      path =
        key
        |> String.trim_leading("CC_")
        |> String.split("__")
        |> Enum.map(&String.downcase/1)

      put_path(acc, path, value)
    end)
  end

  defp put_path(map, [key], value), do: Map.put(map, key, coerce(value))

  defp put_path(map, [key | rest], value) do
    child = Map.get(map, key, %{})
    Map.put(map, key, put_path(child, rest, value))
  end

  defp coerce("true"), do: true
  defp coerce("false"), do: false

  defp coerce(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> value
    end
  end

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _key, l, r ->
      if is_map(l) and is_map(r), do: deep_merge(l, r), else: r
    end)
  end

  defp deep_merge(_left, right), do: right

  # -- YAML ------------------------------------------------------------------

  defp read_yaml(path) do
    case :yamerl_constr.file(String.to_charlist(path),
           str_node_as_binary: true,
           map_node_format: :map
         ) do
      [document | _] -> {:ok, normalise_yaml(document)}
      [] -> {:ok, %{}}
    end
  rescue
    error -> {:error, [%{path: path, message: "YAML parse error: #{Exception.message(error)}"}]}
  end

  defp normalise_yaml(map) when is_map(map) do
    Map.new(map, fn {key, value} -> {to_string_key(key), normalise_yaml(value)} end)
  end

  defp normalise_yaml(list) when is_list(list) do
    if charlist?(list),
      do: List.to_string(list),
      else: Enum.map(list, &normalise_yaml/1)
  end

  defp normalise_yaml(:null), do: nil
  defp normalise_yaml(value), do: value

  defp charlist?([]), do: false
  defp charlist?(list), do: Enum.all?(list, &is_integer/1)

  defp to_string_key(key) when is_binary(key), do: key
  defp to_string_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_string_key(key) when is_list(key), do: List.to_string(key)
  defp to_string_key(key), do: inspect(key)
end
