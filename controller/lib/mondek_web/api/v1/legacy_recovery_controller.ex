# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.V1.LegacyRecoveryController do
  use MondekWeb.API.Controller
  alias Mondek.LegacyRecovery

  for operation <- [
        :notification_project_review_legacy_recovery,
        :notification_project_resolve_legacy_recovery
      ] do
    def open_api_operation(unquote(operation)),
      do: MondekWeb.API.Contract.operation(unquote(operation))
  end

  def notification_project_review_legacy_recovery(conn, p) do
    respond(conn, p, fn ->
      LegacyRecovery.review(p["id"], p["action"], operator_actor(conn))
    end)
  end

  def notification_project_resolve_legacy_recovery(conn, p) do
    respond(conn, p, fn ->
      LegacyRecovery.resolve(
        p["id"],
        p["action"],
        p["review_token"],
        operator_actor(conn)
      )
    end)
  end

  defp respond(conn, %{"id" => id}, run) do
    if Ecto.UUID.cast(id) == {:ok, id} do
      case run.() do
        {:ok, result} ->
          reply(conn, result)

        {:error, reason} ->
          error(conn, 409, reason, "Review the current notification and delivery state.")
      end
    else
      error(conn, 422, "invalid_id", "Use a canonical UUID.")
    end
  end
end
