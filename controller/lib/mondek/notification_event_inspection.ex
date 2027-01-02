# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEventInspection do
  @moduledoc """
  Inspect frozen intent by destination. A message can belong to both a deferred
  boundary and its qualifying observation. Facts, replacements and split messages
  do not increase the number of receivers.
  """
  import Ecto.Query
  alias Mondek.{Monitoring, NotificationDelivery, Occurrence, Repo}

  @message_limit 8
  @attempt_limit 5
  @order ~w(covered partial retrying blocked held paused pending delivering ambiguous expired exhausted suppressed superseded skipped)

  def for_occurrences(ids, at, mode \\ :detail, inspected \\ %{})
  def for_occurrences([], _, _, _), do: %{}

  def for_occurrences(ids, at, mode, inspected) do
    # Prior coverage cannot establish the opening intent of an older message.
    # A monitoring split can, however, give a previously coalesced gap its
    # own named message. Only use that event when the child has no opening.
    links =
      query(
        """
          WITH linked AS (
            SELECT m.occurrence_id,f.event_id,e.inserted_at,NULL::text AS purpose,
              bool_or(f.outcome <> 'covered' OR f.reason='coalesced_member') AS own
            FROM notification_event_messages m JOIN notification_event_facts f ON f.id=m.fact_id
            JOIN notification_events e ON e.id=f.event_id
            WHERE m.occurrence_id=ANY($1::uuid[])
              AND (f.outcome <> 'covered' OR f.reason='coalesced_member' OR
                (e.kind='monitoring' AND f.reason='coalesced' AND EXISTS (
                  SELECT FROM monitoring_notice_members n WHERE n.occurrence_id=m.occurrence_id
                    AND n.position IS NOT NULL
                    AND n.gap_id=CASE WHEN f.reason='coalesced' THEN f.native_id::uuid END)))
            GROUP BY m.occurrence_id,f.event_id,e.inserted_at
            UNION ALL
            SELECT o.id,e.id,e.inserted_at,CASE WHEN p.live THEN o.projection->>'purpose' END,true
            FROM occurrences o JOIN notification_events e ON e.id=(o.projection->>'event')::uuid
            JOIN notification_policy_snapshots p ON p.revision=(o.projection->>'revision')::bigint
            WHERE o.id=ANY($1::uuid[]) AND o.projection IS NOT NULL
          ), ranked AS (
            SELECT *,row_number() OVER (PARTITION BY occurrence_id ORDER BY own DESC,inserted_at,event_id) AS position
            FROM linked
          )
          SELECT occurrence_id::text,event_id::text,purpose FROM ranked WHERE own OR position=1 ORDER BY position
        """,
        [Enum.map(ids, &Ecto.UUID.dump!/1)]
      )

    events = links |> Enum.map(&event_key/1) |> Enum.uniq() |> events(at, mode, inspected)

    links
    |> Enum.group_by(& &1["occurrence_id"], &events[event_key(&1)])
    |> Map.new(fn {id, rows} -> {id, Enum.reject(rows, &is_nil/1)} end)
  end

  # Named recoveries retain the original failure event for disclosure checks.
  # Count their receipts separately. A skipped native witness captures routing
  # input only and is never a receiver of a live projected message.
  defp event_key(row), do: {row["event_id"], row["purpose"]}

  defp events([], _, _, _), do: %{}

  defp events(keys, at, mode, inspected) do
    native = for {id, nil} <- keys, do: Ecto.UUID.dump!(id)
    {named, purposes} = keys |> Enum.reject(&is_nil(elem(&1, 1))) |> Enum.unzip()

    # Collapse large interruption memberships before consulting receipts.
    rows =
      query(
        """
          WITH messages AS MATERIALIZED (
            SELECT DISTINCT f.event_id,f.destination_identity,f.destination_id,
              CASE WHEN f.reason='coalesced_member' THEN 'created' ELSE f.outcome END AS outcome,
              m.occurrence_id,NULL::text AS purpose
            FROM notification_event_facts f
            LEFT JOIN notification_event_messages m ON m.fact_id=f.id
            WHERE f.event_id=ANY($1::uuid[])
            UNION ALL
            SELECT target.event_id::uuid,o.projection->>'endpoint',o.projection->>'destination',
              'created',o.id,target.purpose
            FROM unnest($2::text[], $3::text[]) AS target(event_id,purpose)
            JOIN occurrences o ON o.projection IS NOT NULL
              AND o.projection->>'event'=target.event_id
              AND o.projection->>'purpose'=target.purpose
            JOIN notification_policy_snapshots p ON p.revision=(o.projection->>'revision')::bigint
              AND p.live
          )
          SELECT m.event_id::text,m.purpose,m.destination_identity,m.destination_id,m.outcome,
            m.occurrence_id::text,o.obligation_id,o.message_version,o.status,o.inserted_at,
            o.transport_expires_at,c."limit"-c.spent AS remaining,c.handover_until,
            mondek_condition_receipt(o.id) AS accepted,
            s.id IS NOT NULL AS waiting,
            o.status='superseded' AND EXISTS(SELECT FROM attempts a WHERE a.occurrence_id=o.id AND a.status IN ('started','failed_or_ambiguous')) AS uncertain,
            o.condition_fact_id IS NOT NULL AND o.status='superseded' AND EXISTS (
              SELECT FROM occurrences higher WHERE higher.condition_incident_id=o.condition_incident_id
                AND higher.covered_warn_fact_id=o.condition_fact_id
                AND mondek_recipient(higher.destination,higher.payload)=m.destination_identity
                AND mondek_condition_receipt(higher.id)) AS covered
          FROM messages m
          JOIN notification_events e ON e.id=m.event_id
          LEFT JOIN result_streams s ON s.id=e.owner_id AND s.retired_at IS NULL
            AND s.flap_delivery->>'deferred_event_id'=e.id::text
          LEFT JOIN occurrences o ON o.id=m.occurrence_id
          LEFT JOIN correlation_credits c ON c.occurrence_id=o.id
          ORDER BY o.inserted_at DESC,o.message_version DESC,o.attention_revision DESC,o.id
        """,
        [native, named, purposes]
      )

    live = live_work(rows, at, mode, inspected)

    projected =
      rows
      |> Enum.group_by(&event_key/1)
      |> Map.new(fn {{id, _} = key, members} ->
        destinations =
          members
          |> Enum.group_by(& &1["destination_identity"])
          |> Enum.map(fn {key, items} -> destination(key, items, live, mode) end)

        {key, event(id, destinations, mode)}
      end)

    projected = Mondek.NotificationComparisonInspection.attach(projected)
    if mode == :summary, do: projected, else: with_attempts(projected)
  end

  defp live_work(rows, at, mode, inspected) do
    work =
      for %{"status" => s, "occurrence_id" => id, "outcome" => outcome} = row <- rows,
          s in ["pending", "retrying"],
          outcome != "covered",
          mode == :summary or not Map.has_key?(inspected, id),
          uniq: true,
          do: {id, row["purpose"]}

    # Off-page named siblings can span thousands of interruption messages.
    # Inspect the compact control snapshot instead of loading their private
    # payloads and evaluating the native dispatcher for every interruption.
    compact = for {id, purpose} <- work, mode == :summary or not is_nil(purpose), do: id
    detailed = for {id, nil} <- work, mode == :detail, do: id
    detail_gates(detailed, at, inspected) |> Map.merge(summary_gates(compact, at))
  end

  # Use the same snapshot for every row of an event, even when its siblings
  # span pages. Never load rendered messages or run admission for each sibling.
  defp summary_gates([], _), do: %{}

  defp summary_gates(ids, at) do
    Repo.all(
      from o in Occurrence,
        left_join: i in Mondek.Incident,
        on: i.id == o.incident_id,
        left_join: c in Mondek.ConditionIncident,
        on: c.id == o.condition_incident_id,
        left_join: m in Mondek.MonitoringIncident,
        on: m.id == o.monitoring_incident_id,
        left_join: r in Mondek.CorrelationReservation,
        on: r.occurrence_id == o.id and r.status == "reserved",
        where: o.id in ^ids,
        select: %{
          id: o.id,
          kind: o.kind,
          destination: o.destination,
          payload: %{
            "email" => %{
              "from" => o.payload["email"]["from"],
              "destination_id" => o.payload["email"]["destination_id"]
            },
            "webhook_delivery" => %{
              "destination_id" => o.payload["webhook_delivery"]["destination_id"],
              "destination_hash" => o.payload["webhook_delivery"]["destination_hash"]
            }
          },
          incident: map(i, [:status, :acknowledgement_mode, :acknowledged_until]),
          condition: map(c, [:status, :acknowledgement_mode, :acknowledged_until]),
          loss: map(m, [:status, :acknowledgement_mode, :acknowledged_until]),
          # A scoped acknowledgement holds a split only if it covers every
          # admitted interruption still present in that message.
          covered:
            fragment(
              """
              ? IS NULL OR NOT EXISTS (
                SELECT FROM monitoring_notice_members n WHERE n.occurrence_id=?
                  AND n.gap_id=ANY(?) AND NOT (n.gap_id=ANY(?))
              )
              """,
              m.covered_gap_ids,
              o.id,
              m.active_gap_ids,
              m.covered_gap_ids
            ),
          reserved: not is_nil(r.id),
          deadline: o.transport_expires_at,
          holds:
            fragment(
              "CASE WHEN ?.processed_revision = ?.gate_revision AND (?.next_due_at IS NULL OR ?.next_due_at > ?) THEN ?.hold_reasons END",
              o,
              o,
              o,
              o,
              type(^at, :utc_datetime_usec),
              o
            )
        }
    )
    |> Map.new(fn row ->
      ack =
        row.covered and row.kind not in ["resolved", "flapping_recovery"] and
          Enum.any?(
            [row.incident, row.condition, row.loss],
            &Monitoring.acknowledgement_active?(&1, at)
          )

      holds =
        (row.holds || []) --
          ["transport_unavailable", "delivery_disabled", "exact_batch_delivery"]

      held = row.reserved || ack || holds != []

      blocked =
        (not held or not is_nil(row.deadline)) and not NotificationDelivery.available?(row)

      {row.id,
       %{
         "gates" => if(blocked, do: ["transport_unavailable"], else: []),
         "waiting_on_gates" => held
       }}
    end)
  end

  defp detail_gates(ids, at, inspected) do
    # Only load off-page siblings that need gate evaluation. Keep payloads
    # scoped to a single batch even on a large page of unrelated events.
    ids
    |> Enum.chunk_every(100)
    |> Enum.reduce(inspected, fn batch, acc ->
      Repo.all(from o in Occurrence, where: o.id in ^batch)
      |> Monitoring.inspect_occurrences(at, :without_events)
      |> Enum.reduce(acc, fn row, map ->
        Map.put(
          map,
          row["id"],
          Map.take(row, ~w(gates waiting_on_gates next_retry_at gated_until))
        )
      end)
    end)
  end

  defp destination(key, [first | _] = rows, live, mode) do
    work = Enum.reject(rows, &(&1["outcome"] in ["covered", "skipped"]))

    messages =
      work
      |> Enum.filter(& &1["occurrence_id"])
      |> Enum.uniq_by(& &1["occurrence_id"])

    # An ambiguous predecessor and an accepted replacement settle one debt.
    # Preserve both versions in the history while counting the obligation once.
    current =
      if first["purpose"] do
        messages
        |> Enum.group_by(& &1["obligation_id"])
        |> Enum.map(fn {_, versions} ->
          Enum.find(versions, & &1["accepted"]) || Enum.max_by(versions, & &1["message_version"])
        end)
      else
        messages
      end

    states = Enum.map(current, &state(&1, live[&1["occurrence_id"]]))
    status = destination_status(rows, states)

    if mode == :summary do
      %{"status" => status}
    else
      id = first["destination_id"]

      %{
        "id" => id,
        "label" => label(key, id),
        "status" => status,
        "reason" => reason(status),
        "messages" =>
          messages
          |> Enum.take(@message_limit)
          |> Enum.map(&message(&1, live[&1["occurrence_id"]])),
        "more_messages" => length(messages) > @message_limit
      }
    end
  end

  defp label(key, id) do
    case Application.get_env(:mondek, :notification_destinations) do
      %{destinations: %{^id => config}} ->
        if key == configured_key(id, config),
          do: "#{config.label} (#{id})",
          else: "#{id} (prior endpoint)"

      _ ->
        id || "Historical receiver " <> String.slice(key, 0, 8)
    end
  end

  defp configured_key(_id, %{type: :smtp, to: mailbox}) do
    Mondek.NotificationOwnership.key(%{destination: "mailto:" <> mailbox, payload: %{}})
  end

  defp configured_key(id, %{type: :webhook, url: url}) do
    hash = Mondek.WebhookNotification.fingerprint(url)

    Mondek.NotificationOwnership.key(%{
      destination: "webhook:" <> id,
      payload: %{"webhook_delivery" => %{"destination_hash" => hash}}
    })
  end

  defp destination_status(rows, []) do
    cond do
      Enum.any?(rows, &(&1["outcome"] == "deferred" and &1["waiting"])) -> "held"
      Enum.any?(rows, &(&1["outcome"] == "covered")) -> "covered"
      Enum.any?(rows, &(&1["outcome"] == "suppressed")) -> "suppressed"
      true -> "skipped"
    end
  end

  defp destination_status(_, messages) do
    # Superseded parents describe historical work. A receipt on one split
    # child cannot stand in for the other children.
    states =
      messages |> Enum.reject(&(&1 == "superseded")) |> Enum.uniq()

    case states do
      [] ->
        "superseded"

      [single] ->
        single

      _ ->
        cond do
          Enum.all?(states, &(&1 in ["covered", "delivered"])) -> "delivered"
          "delivered" in states -> "partial"
          true -> Enum.find(@order -- ["covered"], &(&1 in states))
        end
    end
  end

  defp message(row, live) do
    status = state(row, live)
    gates = if live, do: live["gates"], else: []
    handover = if "exact_batch_delivery" in gates, do: row["handover_until"]

    %{
      "id" => row["occurrence_id"],
      "version" => row["message_version"],
      "status" => status,
      "remaining_attempts" => row["remaining"],
      "next_action" => if(status == "held", do: held_action(gates), else: action(status)),
      "next_at" =>
        if(live && status in ["pending", "retrying", "held"],
          do: live["next_retry_at"] || live["gated_until"]
        ),
      "deadline" => iso(row["transport_expires_at"] || handover)
    }
  end

  defp state(%{"accepted" => true}, _), do: "delivered"
  defp state(%{"covered" => true}, _), do: "covered"
  defp state(%{"status" => s}, _) when s in ["expired", "suppressed", "exhausted"], do: s
  defp state(%{"status" => "superseded", "uncertain" => true}, _), do: "ambiguous"
  defp state(%{"status" => "superseded"}, _), do: "superseded"
  defp state(%{"status" => "delivered"}, _), do: "ambiguous"
  defp state(%{"status" => "delivering"}, _), do: "delivering"

  defp state(row, live) do
    cond do
      not NotificationDelivery.enabled?() -> "paused"
      live && "transport_unavailable" in live["gates"] -> "blocked"
      live && live["waiting_on_gates"] -> "held"
      true -> row["status"]
    end
  end

  defp action("retrying"), do: "Retry delivery"
  defp action("blocked"), do: "Restore the original destination"
  defp action("paused"), do: "Resume delivery"
  defp action("pending"), do: "Attempt delivery"
  defp action("delivering"), do: "Await receiver response"
  defp action("exhausted"), do: "Review attempts before retrying"
  defp action("ambiguous"), do: "Verify receipt with the receiver"
  defp action(_), do: "No further action"

  defp held_action(gates) do
    cond do
      "exact_batch_delivery" in gates ->
        "Recheck case batch delivery"

      "case_coverage" in gates ->
        "Recheck parent notification coverage"

      "case_acknowledgement" in gates ->
        "Recheck case acknowledgement"

      "maintenance" in gates ->
        "Recheck maintenance coverage"

      "acknowledgement" in gates or "individual_acknowledgement" in gates ->
        "Recheck acknowledgement"

      "higher_severity_delivery" in gates ->
        "Recheck higher severity delivery"

      "warning_evidence" in gates ->
        "Await warning evidence"

      true ->
        "Recheck delivery conditions"
    end
  end

  defp reason("delivered"), do: "Receiver accepted delivery."
  defp reason("partial"), do: "Only some messages have been accepted."
  defp reason("covered"), do: "Existing work covers this destination."
  defp reason("held"), do: "Waiting for delivery conditions to clear."
  defp reason("blocked"), do: "The original transport is unavailable."
  defp reason("paused"), do: "Notification delivery is paused."
  defp reason("expired"), do: "The transport restoration deadline passed."
  defp reason("retrying"), do: "Delivery failed or acceptance is uncertain."
  defp reason("exhausted"), do: "Automatic attempts ended without confirmed acceptance."
  defp reason("suppressed"), do: "Notification policy suppressed this message."
  defp reason("superseded"), do: "Later evidence replaced this work."
  defp reason("ambiguous"), do: "Receiver acceptance is unknown."
  defp reason("skipped"), do: "No message was required."
  defp reason("delivering"), do: "An attempt started without a recorded result."
  defp reason("pending"), do: "Delivery is queued."

  defp event(id, targets, mode) do
    counts = Enum.frequencies_by(targets, & &1["status"])
    delivered = Map.get(counts, "delivered", 0)
    total = length(targets) - Map.get(counts, "skipped", 0)
    extras = for status <- @order, count = counts[status], do: "#{count} #{status}"
    summary = Enum.join(["#{delivered} of #{total} delivered" | extras], " · ")
    event = %{"id" => id, "summary" => summary, "total" => total, "delivered" => delivered}

    if mode == :summary,
      do: event,
      else: Map.put(event, "destinations", Enum.sort_by(targets, & &1["label"]))
  end

  defp with_attempts(events) do
    ids =
      for {_, event} <- events,
          d <- event["destinations"],
          m <- d["messages"],
          uniq: true,
          do: Ecto.UUID.dump!(m["id"])

    by_message = attempts(ids)

    Map.new(events, fn {id, event} ->
      {id,
       update_in(event, ["destinations", Access.all(), "messages", Access.all()], fn m ->
         history = Map.get(by_message, m["id"], [])

         Map.merge(m, %{
           "attempts" => Enum.take(history, @attempt_limit),
           "more_attempts" => length(history) > @attempt_limit
         })
       end)}
    end)
  end

  defp attempts([]), do: %{}

  defp attempts(ids) do
    query(
      """
        SELECT src.id::text AS message,a.id::text,a.status,a.started_at,a.finished_at,a.via
        FROM unnest($1::uuid[]) AS src(id)
        CROSS JOIN LATERAL (
          SELECT t.id,t.status,t.started_at,t.finished_at,
            CASE WHEN EXISTS(SELECT FROM notification_burst_links b WHERE b.attempt_id=t.id)
              THEN 'burst' ELSE 'native' END AS via
            FROM attempts t WHERE t.occurrence_id=src.id
          UNION ALL
          SELECT t.id,t.status,t.started_at,t.finished_at,'case' AS via
            FROM correlation_reservations r JOIN correlation_attempts t ON t.batch_id=r.batch_id
            WHERE r.occurrence_id=src.id AND t.kind='failure'
          ORDER BY started_at DESC,id DESC LIMIT $2
        ) a ORDER BY a.started_at DESC,a.id DESC
      """,
      [ids, @attempt_limit + 1]
    )
    |> Enum.group_by(& &1["message"], fn row ->
      row
      |> Map.delete("message")
      |> Map.update!("started_at", &iso/1)
      |> Map.update!("finished_at", &iso/1)
    end)
  end

  defp iso(nil), do: nil
  defp iso(%NaiveDateTime{} = dt), do: dt |> DateTime.from_naive!("Etc/UTC") |> Monitoring.iso()
  defp iso(dt), do: Monitoring.iso(dt)

  defp query(sql, params) do
    result = Repo.query!(sql, params)
    Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))
  end
end
