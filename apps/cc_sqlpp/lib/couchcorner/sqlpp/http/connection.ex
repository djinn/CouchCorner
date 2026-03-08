# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.HTTP.Connection do
  @moduledoc """
  Ranch protocol for the query HTTP endpoint.

  One process per connection, one request at a time, with pipelined leftovers kept in the
  process. A handler crash returns `500` and closes that connection; it cannot take down the
  listener or another connection.
  """

  alias CouchCorner.Core.HTTP

  @doc false
  def start_link(ref, transport, opts) do
    pid = :proc_lib.spawn_link(__MODULE__, :init, [ref, transport, opts])
    {:ok, pid}
  end

  @doc false
  def init(ref, transport, opts) do
    {:ok, socket} = :ranch.handshake(ref)
    loop(socket, transport, "", opts)
  end

  defp loop(socket, transport, buffer, opts) do
    case HTTP.read_request(transport, socket, buffer) do
      {:ok, request, rest, connection} ->
        keep_alive = Keyword.get(connection, :keep_alive, false)

        {status, headers, body} = dispatch(request, opts)

        headers =
          if status == 401, do: headers ++ CouchCorner.SQLPP.HTTP.Service.challenge(), else: headers

        :ok = transport.send(socket, HTTP.response(status, headers, body, keep_alive: keep_alive))

        if keep_alive do
          loop(socket, transport, rest, opts)
        else
          transport.close(socket)
        end

      :closed ->
        :ok

      {:error, reason} ->
        status = if reason == :headers_too_large, do: 431, else: 400

        body = Jason.encode!(%{"error" => %{"kind" => "bad_request", "message" => inspect(reason)}})

        _ =
          transport.send(
            socket,
            HTTP.response(status, [{"Content-Type", "application/json"}], body)
          )

        transport.close(socket)
    end
  end

  defp dispatch(request, opts) do
    handler = Keyword.get(opts, :handler, CouchCorner.SQLPP.HTTP.Service)
    handler.handle(request, opts)
  rescue
    error ->
      body =
        Jason.encode!(%{
          "errors" => [%{"code" => 5000, "msg" => "Internal error", "retry" => false}],
          "status" => "errors"
        })

      _ = error
      {500, [{"Content-Type", "application/json"}], body}
  end
end
