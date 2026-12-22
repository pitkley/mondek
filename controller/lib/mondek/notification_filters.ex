# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationFilters do
  @moduledoc "Bounded list filters shared by notification queries and their chip picker."
  import Ecto.Query

  @recoveries ~w(resolved flapping_recovery)

  # Expiry ends delivery, but operators still need to see an undelivered
  # failure while the owner is open. Keep this separate from retry eligibility.
  def outstanding(query, wanted \\ true) do
    outstanding =
      dynamic(
        [o],
        o.status not in ["delivered", "superseded", "suppressed", "expired"] or
          (o.status == "expired" and o.kind not in @recoveries and
             fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload) and
             (exists(
                from i in Mondek.Incident,
                  where: i.id == parent_as(:notice).incident_id and i.status == "open"
              ) or
                exists(
                  from i in Mondek.ConditionIncident,
                    where: i.id == parent_as(:notice).condition_incident_id and i.status == "open"
                ) or
                exists(
                  from i in Mondek.MonitoringIncident,
                    where:
                      i.id == parent_as(:notice).monitoring_incident_id and i.status == "open"
                )))
      )

    # Keep the choice visible to PostgreSQL even with a generic prepared plan.
    # A boolean parameter here hides both partial index predicates.
    filter = if wanted, do: outstanding, else: dynamic(not (^outstanding))
    from o in query, as: :notice, where: ^filter
  end

  def outstanding_expiry?(%{"payload" => %{"flapping" => %{"health" => "OK"}}}), do: false

  def outstanding_expiry?(%{"status" => "expired", "incident_status" => "open", "kind" => kind}),
    do: kind not in @recoveries

  def outstanding_expiry?(_), do: false

  @choices %{
    "notification_status" => [
      {"unresolved", "Outstanding"},
      {"exhausted", "Exhausted retries"},
      {"pending", "Queued"},
      {"retrying", "Retrying"},
      {"delivering", "In progress"},
      {"delivered", "Receiver accepted"},
      {"suppressed", "Suppressed"},
      {"superseded", "Superseded"},
      {"expired", "Expired"},
      {"all", "Any status"}
    ],
    "notification_event" => [
      {"firing", "Failure"},
      {"update", "Failure update"},
      {"flapping_recovery", "Temporary recovery"},
      {"flapping_started", "Flapping started"},
      {"flapping_ended", "Flapping ended"},
      {"resolved", "Incident ended"}
    ],
    "notification_channel" => [{"email", "Email"}, {"webhook", "Webhook"}],
    "notification_type" => [{"health", "Health incident"}, {"loss", "Monitoring loss"}]
  }
  def fields,
    do: [
      {"notification_status", "Status", "info"},
      {"notification_event", "Event", "pulse"},
      {"notification_channel", "Channel", "send"},
      {"notification_type", "Type", "grid"}
    ]

  def choices(field), do: Map.get(@choices, field, [])

  def params(params) when is_map(params) do
    selected =
      for {field, choices} <- @choices,
          value = params[field],
          List.keymember?(choices, value, 0),
          into: %{},
          do: {field, value}

    selected = Map.put_new(selected, "notification_status", "unresolved")

    selected =
      case params["search"] do
        value when is_binary(value) and byte_size(value) <= 800 ->
          if String.valid?(value),
            do:
              Map.put(selected, "search", String.slice(String.replace(value, <<0>>, ""), 0, 200)),
            else: selected

        _ ->
          selected
      end

    selected = Map.reject(selected, fn {key, value} -> key == "search" && value == "" end)

    case integer(params["notification_page"]) do
      page when page > 1 -> Map.put(selected, "notification_page", min(page, 100_000))
      _ -> selected
    end
  end

  def params(_), do: params(%{})
  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) and byte_size(value) <= 10 do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> 1
    end
  end

  defp integer(_), do: 1
end
