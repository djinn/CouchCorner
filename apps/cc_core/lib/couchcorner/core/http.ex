# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.HTTP do
  @moduledoc """
  The small part of HTTP/1.1 the gateway needs.

  There is no general-purpose HTTP framework here on purpose. The server exposes a handful of
  endpoints whose request and response shapes are fixed by the Couchbase API, and the parsing
  rules that matter are the ones that are easy to get wrong:

    * header names are case-insensitive, header values are trimmed, and duplicate headers are
      joined in order;
    * `Content-Length` is authoritative; a body without it is empty and a chunked body is refused
      rather than half-read;
    * request targets are split at the first `?` and percent-decoded per component;
    * a response always carries a correct `Content-Length`, so a client cannot mistake a
      truncated body for a complete one.

  The parser is transport-agnostic: it takes a socket and the transport module Ranch gave the
  connection, so the same code serves plaintext and TLS.
  """

  defmodule Request do
    @moduledoc false
    defstruct [:method, :path, :query_string, :version, :headers, :body]

    @type t :: %__MODULE__{
            method: String.t(),
            path: String.t(),
            query_string: String.t(),
            version: String.t(),
            headers: %{String.t() => String.t()},
            body: binary()
          }
  end

  @max_header_bytes 65_536
  @max_body_bytes 67_108_864
  @default_recv_timeout 30_000

  @status_text %{
    100 => "Continue",
    200 => "OK",
    201 => "Created",
    202 => "Accepted",
    204 => "No Content",
    400 => "Bad Request",
    401 => "Unauthorized",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    409 => "Conflict",
    411 => "Length Required",
    413 => "Payload Too Large",
    415 => "Unsupported Media Type",
    429 => "Too Many Requests",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    503 => "Service Unavailable"
  }

  @doc """
  Read one request from the socket.

  `buffer` is whatever was left over from a previous read (a pipelined request). Returns the
  request, the remaining bytes, and a flag saying whether the connection can be reused.
  """
  @spec read_request(:ranch_tcp | :ranch_ssl, port(), binary(), keyword()) ::
          {:ok, Request.t(), binary(), keyword()} | :closed | {:error, term()}
  def read_request(transport, socket, buffer, opts \\ []) do
    timeout = Keyword.get(opts, :recv_timeout, @default_recv_timeout)

    with {:ok, head, rest} <- read_head(transport, socket, buffer, timeout),
         {:ok, request, rest} <- parse_head(head, rest),
         {:ok, body, rest} <- read_body(transport, socket, rest, request, timeout) do
      {:ok, %{request | body: body}, rest, connection_options(request)}
    end
  end

  defp read_head(transport, socket, buffer, timeout) do
    case :binary.match(buffer, "\r\n\r\n") do
      {position, 4} ->
        {:ok, binary_part(buffer, 0, position),
         binary_part(buffer, position + 4, byte_size(buffer) - position - 4)}

      :nomatch ->
        if byte_size(buffer) > @max_header_bytes do
          {:error, :headers_too_large}
        else
          case recv(transport, socket, timeout) do
            {:ok, data} -> read_head(transport, socket, buffer <> data, timeout)
            other -> other
          end
        end
    end
  end

  defp parse_head(head, rest) do
    [request_line | header_lines] = String.split(head, "\r\n")

    with {:ok, method, target, version} <- parse_request_line(request_line),
         {:ok, headers} <- parse_headers(header_lines),
         {:ok, path, query_string} <- split_target(target) do
      {:ok,
       %Request{
         method: method,
         path: path,
         query_string: query_string,
         version: version,
         headers: headers
       }, rest}
    end
  end

  defp parse_request_line(line) do
    case String.split(line, " ", parts: 3) do
      [method, target, version] when version in ["HTTP/1.1", "HTTP/1.0"] ->
        {:ok, String.upcase(method), target, version}

      _ ->
        {:error, :bad_request_line}
    end
  end

  defp parse_headers(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn line, {:ok, headers} ->
      case :binary.split(line, ":") do
        [name, value] ->
          name = name |> String.trim() |> String.downcase()
          value = String.trim(value)

          headers =
            case Map.fetch(headers, name) do
              {:ok, existing} -> Map.put(headers, name, existing <> ", " <> value)
              :error -> Map.put(headers, name, value)
            end

          {:cont, {:ok, headers}}

        _ ->
          {:halt, {:error, :bad_header}}
      end
    end)
  end

  defp split_target(target) do
    case :binary.split(target, "?") do
      [path] -> {:ok, decode_path(path), ""}
      [path, query] -> {:ok, decode_path(path), query}
    end
  end

  defp decode_path(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", &URI.decode/1)
  end

  defp read_body(transport, socket, rest, request, timeout) do
    cond do
      Map.has_key?(request.headers, "transfer-encoding") ->
        {:error, :chunked_not_supported}

      true ->
        case Map.fetch(request.headers, "content-length") do
          :error ->
            {:ok, "", rest}

          {:ok, text} ->
            with {:ok, length} <- parse_length(text) do
              if length > @max_body_bytes do
                {:error, :body_too_large}
              else
                read_exact(transport, socket, rest, length, timeout)
              end
            end
        end
    end
  end

  defp parse_length(text) do
    case Integer.parse(text) do
      {length, ""} when length >= 0 -> {:ok, length}
      _ -> {:error, :bad_content_length}
    end
  end

  defp read_exact(_transport, _socket, buffer, length, _timeout) when byte_size(buffer) >= length do
    {:ok, binary_part(buffer, 0, length), binary_part(buffer, length, byte_size(buffer) - length)}
  end

  defp read_exact(transport, socket, buffer, length, timeout) do
    case recv(transport, socket, timeout) do
      {:ok, data} -> read_exact(transport, socket, buffer <> data, length, timeout)
      other -> other
    end
  end

  defp recv(transport, socket, timeout) do
    case transport.recv(socket, 0, timeout) do
      {:ok, data} -> {:ok, data}
      {:error, :closed} -> :closed
      {:error, reason} -> {:error, reason}
    end
  end

  defp connection_options(request) do
    connection = Map.get(request.headers, "connection", "") |> String.downcase()

    keep_alive =
      case {request.version, connection} do
        {"HTTP/1.0", value} -> value == "keep-alive"
        {_, value} -> value != "close"
      end

    [keep_alive: keep_alive]
  end

  @doc "Read a query string into a map of string values."
  @spec parse_query_string(String.t()) :: %{String.t() => String.t()}
  def parse_query_string(""), do: %{}

  def parse_query_string(query_string) do
    query_string
    |> URI.query_decoder()
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      Map.update(acc, key, value, fn existing -> existing <> "," <> value end)
    end)
  end

  @doc "Build a response as iodata."
  @spec response(non_neg_integer(), [{String.t(), String.t()}], iodata(), keyword()) :: iodata()
  def response(status, headers, body, opts \\ []) do
    body = IO.iodata_to_binary(body)
    keep_alive = Keyword.get(opts, :keep_alive, false)

    base = [
      {"Content-Length", Integer.to_string(byte_size(body))},
      {"Date", http_date()},
      {"Server", "CouchCorner"},
      {"Connection", if(keep_alive, do: "keep-alive", else: "close")}
    ]

    headers = merge_headers(base, headers)

    [
      "HTTP/1.1 #{status} #{Map.get(@status_text, status, "Unknown")}\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n",
      body
    ]
  end

  defp merge_headers(base, extra) do
    extra_names = MapSet.new(extra, fn {name, _} -> String.downcase(name) end)

    Enum.reject(base, fn {name, _} -> MapSet.member?(extra_names, String.downcase(name)) end) ++
      extra
  end

  defp http_date do
    {{year, month, day}, {hour, minute, second}} = :calendar.universal_time()

    weekday =
      :calendar.day_of_the_week(year, month, day)
      |> then(&Enum.at(~w(Mon Tue Wed Thu Fri Sat Sun), &1))

    month_name = Enum.at(~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec), month - 1)

    :io_lib.format("~s, ~2..0b ~s ~4..0b ~2..0b:~2..0b:~2..0b GMT", [
      weekday,
      day,
      month_name,
      year,
      hour,
      minute,
      second
    ])
    |> IO.iodata_to_binary()
  end
end
