# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OperatorSessionController do
  use Phoenix.Controller, formats: [:html]

  def logout(conn, _) do
    case conn.private[:mondek_operator] do
      {_, _} -> MondekWeb.OperatorAccess.logout(conn)
      nil -> send_resp(conn, 404, "")
    end
  end

  def signed_out(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_content_type("text/html")
    |> send_resp(
      200,
      ~s(<!doctype html><html lang="en"><meta charset="utf-8"><title>Mondek session ended</title><h1>Mondek session ended</h1><p>Your gateway session may still be active.</p><a href="/">Return to Mondek</a></html>)
    )
    |> halt()
  end
end
