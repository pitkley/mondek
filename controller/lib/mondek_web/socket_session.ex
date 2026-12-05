# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.SocketSession do
  @moduledoc false
  @behaviour Plug.Session.Store
  alias Plug.Session.COOKIE

  defdelegate init(options), to: COOKIE
  defdelegate put(conn, id, session, options), to: COOKIE
  defdelegate delete(conn, id, options), to: COOKIE

  def get(conn, cookie, options) do
    {id, session} = COOKIE.get(conn, cookie, options)

    case conn.private[:mondek_operator] do
      {reference, _} = proof ->
        {id,
         session
         |> Map.delete("operator_token")
         |> Map.put("operator_upgrade", proof)
         |> Map.put("live_socket_id", Mondek.OperatorSessions.socket_id(reference))}

      nil ->
        {id, session}
    end
  end
end
