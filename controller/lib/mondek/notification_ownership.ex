# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationOwnership do
  @moduledoc """
  One frozen occurrence per recipient. An admitted native attempt can require a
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

  def recoveries(id, scope) do
    # Match the most recent recovery separately for each destination. A
    # suppressed temporary recovery ends a cycle but never settles the debt.
    recoveries =
      from r in Occurrence,
        where: r.incident_id == ^id,
        where:
          r.kind == "flapping_recovery" or fragment("?->'flapping'->>'health' = 'OK'", r.payload),
        where:
          fragment(
            "mondek_recipient(?,?) = mondek_recipient(?,?)",
            r.destination,
            r.payload,
            parent_as(:failure).destination,
            parent_as(:failure).payload
          ),
        select: coalesce(max(r.attention_revision), 0)

    recoveries =
      if scope == :unresolved,
        do: from(r in recoveries, where: r.status == "delivered"),
        else: recoveries

    from(o in Occurrence,
      as: :failure,
      where:
        o.incident_id == ^id and
          o.kind in ["firing", "update", "flapping_started", "flapping_ended"],
      where: fragment("?->'flapping'->>'health' IS DISTINCT FROM 'OK'", o.payload),
      where: o.attention_revision > subquery(recoveries)
    )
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
