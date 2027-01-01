# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.V1.NotificationsController do
  use MondekWeb.API.Controller

  alias Mondek.{
    Monitoring,
    NotificationPolicy,
    NotificationQualification,
    NotificationRestrictions
  }

  for action <-
        ~w(notification_project_review_release notification_project_release notification_project_apply notification_project_review_removal notification_project_remove notification_project_deny notification_project_review_restore notification_project_restore notification_project_review_replacement notification_project_replace)a do
    def open_api_operation(unquote(action)), do: MondekWeb.API.Contract.operation(unquote(action))
    def unquote(action)(conn, params), do: manage(conn, unquote(action), params)
  end

  def open_api_operation(:notifications), do: MondekWeb.API.Contract.operation(:notifications)
  def open_api_operation(:notification), do: MondekWeb.API.Contract.operation(:notification)

  def open_api_operation(:retry_notification),
    do: MondekWeb.API.Contract.operation(:retry_notification)

  for operation <- [
        :notification_decisions,
        :review_send_now,
        :send_now,
        :review_provider_withdrawal,
        :withdraw_provider
      ] do
    def open_api_operation(unquote(operation)),
      do: MondekWeb.API.Contract.operation(unquote(operation))
  end

  def notification_decisions(conn, p),
    do:
      reply(
        conn,
        Mondek.NotificationDecisions.list(Map.get(p, "filter", "all"), Map.get(p, "page", 1))
      )

  def review_provider_withdrawal(conn, _),
    do:
      decision_result(
        conn,
        Mondek.NotificationPublication.review_withdrawal(operator_actor(conn))
      )

  def withdraw_provider(conn, p),
    do:
      decision_result(
        conn,
        Mondek.NotificationPublication.withdraw(p["review_token"], operator_actor(conn))
      )

  def review_send_now(conn, p),
    do:
      decision_result(
        conn,
        Mondek.NotificationDecisions.review(p["omission"], operator_actor(conn))
      )

  def send_now(conn, p),
    do:
      decision_result(
        conn,
        Mondek.NotificationDecisions.apply_review(
          p["omission"],
          p["review_token"],
          operator_actor(conn)
        )
      )

  defp decision_result(conn, {:ok, result}), do: reply(conn, result)

  defp decision_result(conn, {:error, reason}),
    do: error(conn, 409, reason, "Check current eligibility and review the action again.")

  def open_api_operation(:notification_project_preview),
    do: MondekWeb.API.Contract.operation(:notification_project_preview)

  def notification_project_preview(conn, params),
    do: respond(conn, Mondek.NotificationProjectPreview.review(params, operator_actor(conn)))

  # A denial cannot protect installation-wide delivery before the first apply.
  defp manage(conn, action, p) do
    cond do
      action != :notification_project_apply and not NotificationPolicy.ever_live?() ->
        error(conn, 409, "inactive_route", "No routing project has been applied.")

      Enum.any?(~w(id request_id), fn key ->
        Map.has_key?(p, key) and Ecto.UUID.cast(p[key]) != {:ok, p[key]}
      end) ->
        error(conn, 422, "invalid_id", "Use a canonical UUID.")

      true ->
        case change(action, p, operator_actor(conn)) do
          {:ok, result} ->
            reply(conn, result)

          {:error, {:activation_timeout, revision, pending}} ->
            error(conn, 409, "activation_timeout", "Policy activation timed out.", %{
              revision: revision,
              pending_restrictions: pending
            })

          {:error, {:deny_first, ids}} ->
            error(conn, 409, "deny_first", "Commit restrictions before reserving capacity.", %{
              recipients: ids
            })

          {:error, {:conflict, _}} ->
            error(conn, 409, "stale_review", "Review the project again before applying.")

          {:error, reason} when is_atom(reason) ->
            error(
              conn,
              409,
              reason,
              "Change was not applied. Review current policy and delivery state."
            )

          {:error, _} ->
            error(conn, 422, "invalid_project", "Review the project before applying.")
        end
    end
  rescue
    ArgumentError -> error(conn, 422, "invalid_request", "Check the recipient and scope.")
  end

  defp change(action, p, actor)
       when action in [:notification_project_review_release, :notification_project_release],
       do: NotificationQualification.release(p, actor)

  defp change(:notification_project_apply, p, actor) do
    with {:ok, revision} <-
           NotificationPolicy.install(p["manifest"], p["review_token"], p["revision"], actor,
             live: true
           ),
         do: {:ok, %{revision: revision, live: true}}
  end

  defp change(:notification_project_review_removal, _, _), do: NotificationPolicy.review_removal()

  defp change(:notification_project_remove, p, actor) do
    with {:ok, revision} <-
           NotificationPolicy.remove(p["review_token"], p["revision"], actor, live: true),
         do: {:ok, %{revision: revision, live: false}}
  end

  defp change(:notification_project_deny, p, actor) do
    with {:ok, status} <-
           NotificationRestrictions.deny(p["request_id"], p["recipient"], p["scope"], actor),
         do: {:ok, %{request_id: p["request_id"], status: status}}
  end

  defp change(:notification_project_review_restore, p, _),
    do: NotificationRestrictions.review_restore(p["id"])

  defp change(:notification_project_restore, p, actor) do
    with {:ok, status} <- NotificationRestrictions.cancel(p["id"], p["review_token"], actor),
         do: {:ok, %{request_id: p["id"], status: status}}
  end

  defp change(:notification_project_review_replacement, p, _) do
    with {:ok, review} <- NotificationQualification.review(p["id"]),
         do: {:ok, %{review_token: review.token, warning: review.warning}}
  end

  defp change(:notification_project_replace, p, actor) do
    with {:ok, row} <- NotificationQualification.replace(p["id"], p["review_token"], actor),
         do: {:ok, Map.take(row, [:id, :message_version])}
  end

  def notifications(conn, params),
    do:
      reply(
        conn,
        Monitoring.delivery_inspection(Map.put(params, "notification_page", params["page"] || 1))
      )

  def notification(conn, %{"id" => id}) do
    case Mondek.Inspection.notification_detail(id, Monitoring.now()) do
      nil -> conn |> put_status(:not_found) |> reply(%{error: "Notification not found."})
      notification -> reply(conn, notification)
    end
  end

  def retry_notification(conn, %{"id" => id} = p),
    do:
      respond(
        conn,
        Monitoring.retry_notification(id, p["reason"], Monitoring.now(), operator_actor(conn))
      )
end
