# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.V1.ExhaustedNotificationsController do
  use MondekWeb.API.Controller
  alias Mondek.ExhaustedNotifications

  for operation <- [
        :notification_project_list_exhausted,
        :notification_project_review_exhausted_destination,
        :notification_project_resolve_exhausted_destination,
        :notification_project_review_exhausted,
        :notification_project_resolve_exhausted
      ] do
    def open_api_operation(unquote(operation)),
      do: MondekWeb.API.Contract.operation(unquote(operation))
  end

  def notification_project_list_exhausted(conn, p) do
    result(conn, %{"id" => p["cursor"]}, fn ->
      ExhaustedNotifications.list(p["destination"], p["cursor"])
    end)
  end

  def notification_project_review_exhausted_destination(conn, p) do
    result(conn, fn ->
      ExhaustedNotifications.review_destination(
        p["destination"],
        p["action"],
        operator_actor(conn)
      )
    end)
  end

  def notification_project_resolve_exhausted_destination(conn, p) do
    result(conn, fn ->
      ExhaustedNotifications.resolve_destination(
        p["destination"],
        p["action"],
        p["review_token"],
        operator_actor(conn)
      )
    end)
  end

  def notification_project_review_exhausted(conn, p) do
    result(conn, p, fn ->
      ExhaustedNotifications.review(p["id"], p["action"], operator_actor(conn))
    end)
  end

  def notification_project_resolve_exhausted(conn, p) do
    result(conn, p, fn ->
      ExhaustedNotifications.resolve(
        p["id"],
        p["action"],
        p["review_token"],
        operator_actor(conn)
      )
    end)
  end

  defp result(conn, %{"id" => id}, run) do
    if is_nil(id) or Ecto.UUID.cast(id) == {:ok, id} do
      result(conn, run)
    else
      error(conn, 422, "invalid_id", "Use a canonical UUID.")
    end
  end

  defp result(conn, run) do
    case run.() do
      {:ok, result} ->
        reply(conn, result)

      {:error, reason} ->
        error(conn, 409, reason, "Review the current notification and delivery state.")
    end
  end
end
