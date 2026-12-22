# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :mondek

  @session_options [
    store: :cookie,
    key: "_mondek",
    signing_salt: "local-slice",
    same_site: "Lax"
  ]
  def session_options, do: @session_options

  def socket_session_options, do: Keyword.put(@session_options, :store, MondekWeb.SocketSession)

  socket "/live", MondekWeb.OperatorSocket,
    websocket: [connect_info: [session: {__MODULE__, :socket_session_options, []}]],
    longpoll: false

  plug Plug.Static, at: "/", from: :mondek, gzip: false, only: ~w(assets images favicon.ico)
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]
  plug MondekWeb.MCPPlug

  plug MondekWeb.API.Parsers,
    # Multipart form fields share the request budget. No routes accept uploaded files.
    parsers: [:urlencoded, {:multipart, file_length: 0}, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    body_reader: {MondekWeb.BodyReader, :read_body, []},
    length: 4_194_304

  plug :apply_method_override
  plug Plug.Head
  plug MondekWeb.RuntimeSession, @session_options
  plug MondekWeb.Router

  defp apply_method_override(conn, options), do: MondekWeb.Ingress.method_override(conn, options)
end
