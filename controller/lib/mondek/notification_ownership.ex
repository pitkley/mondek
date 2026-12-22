# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationOwnership do
  @moduledoc """
  One obligation per event and recipient. An admitted native attempt can require a
  terminal notice even if delivery was ambiguous. Exact batches own their own
  terminal receipts. Call under the native owner's lock when planning work.
  """
  import Ecto.Query
  alias Mondek.{Occurrence, Repo}

  def key(%{destination: address, payload: payload}) do
    hash = get_in(payload, ["webhook_delivery", "destination_hash"]) || ""
    :crypto.hash(:sha256, [address, "\n", hash]) |> Base.encode16(case: :lower)
  end

  def current do
    adapter = Application.get_env(:mondek, :notification_adapter, :webhook)
    webhook = Application.get_env(:mondek, :webhook)

    cond do
      adapter == :off ->
        nil

      adapter == :smtp ->
        key(%{
          destination: "mailto:" <> Application.fetch_env!(:mondek, :smtp)[:to],
          payload: %{}
        })

      webhook ->
        hash =
          Mondek.WebhookNotification.fingerprint(
            Map.fetch!(webhook.destinations, webhook.active).url
          )

        key(%{
          destination: "webhook:" <> webhook.active,
          payload: %{"webhook_delivery" => %{"destination_hash" => hash}}
        })

      true ->
        key(%{destination: Application.fetch_env!(:mondek, :webhook_url), payload: %{}})
    end
  end

  def for_recipient(query, key) do
    from o in query, where: fragment("mondek_recipient(?,?)", o.destination, o.payload) == ^key
  end

  def attempted(owner, id) when owner in [:monitoring_incident_id, :condition_incident_id] do
    from(o in Occurrence, where: field(o, ^owner) == ^id and o.kind == "firing")
    |> recipients()
  end

  # Before 0.0.16 every temporary OK closed an incident. The newest closed
  # incident is only the display anchor. Its recipient may never have received
  # the failure which a previous suppressed resolution left outstanding.
  def historical_recoveries(stream) do
    episode = stream.flap_delivery["episode_id"]

    if episode && episode == stream.flapping["episode_id"] do
      from(o in Occurrence,
        join: i in Mondek.Incident,
        on: i.id == o.incident_id,
        join: r in Occurrence,
        on: r.incident_id == i.id,
        where: i.stream_id == ^stream.id and i.status == "closed",
        where:
          r.kind == "resolved" and r.status == "suppressed" and
            fragment("?->>'episode_id'", r.suppression) == ^episode,
        where: o.kind in ["firing", "update", "flapping_started", "flapping_ended"],
        where: fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload)
      )
      |> recipients()
    else
      []
    end
  end

  # An accepted temporary OK does not transfer the eventual stability
  # boundary to whichever transport happens to be configured at closure.
  def recoveries(id, :stability) do
    from(o in Occurrence,
      where:
        o.incident_id == ^id and
          o.kind in ["firing", "update", "flapping_started", "flapping_ended"],
      where: fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload)
    )
    |> recipients()
  end

  def recoveries(id, scope) do
    # Match the most recent recovery separately for each destination. A
    # suppressed temporary recovery ends a cycle but never settles the debt.
    recoveries =
      from r in Occurrence,
        where: r.incident_id == ^id,
        where:
          r.kind == "flapping_recovery" or fragment("?->'flapping'->>'health' = 'OK'", r.payload),
        group_by: fragment("mondek_recipient(?,?)", r.destination, r.payload),
        select: %{
          recipient: fragment("mondek_recipient(?,?)", r.destination, r.payload),
          revision: max(r.attention_revision)
        }

    recoveries =
      if scope == :unresolved,
        do:
          from(r in recoveries,
            where:
              r.status == "delivered" or
                fragment(
                  "EXISTS (SELECT 1 FROM attempts WHERE occurrence_id=? AND status='accepted')",
                  r.id
                )
          ),
        else: recoveries

    failures =
      from o in Occurrence,
        left_join: r in subquery(recoveries),
        on: r.recipient == fragment("mondek_recipient(?,?)", o.destination, o.payload),
        where:
          o.incident_id == ^id and
            o.kind in ["firing", "update", "flapping_started", "flapping_ended"],
        where: fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload),
        where: o.attention_revision > coalesce(r.revision, 0)

    case scope do
      :unresolved ->
        failures

      :current_cycle ->
        from o in failures,
          left_join: s in "flap_summaries",
          on:
            s.incident_id == o.incident_id and
              s.recipient == fragment("mondek_recipient(?,?)", o.destination, o.payload),
          where: o.attention_revision > coalesce(s.last_recovery, 0)
    end
    |> recipients()
  end

  defp recipients(query) do
    Repo.all(
      from o in query,
        where: fragment("EXISTS (SELECT 1 FROM attempts WHERE occurrence_id=?)", o.id),
        distinct: fragment("mondek_recipient(?,?)", o.destination, o.payload),
        order_by: [desc: o.attention_revision, desc: o.inserted_at, desc: o.id],
        select: map(o, [:destination, :payload])
    )
  end
end
