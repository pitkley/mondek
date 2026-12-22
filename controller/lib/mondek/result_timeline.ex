# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ResultTimeline do
  @moduledoc """
  Read-only history of one admitted result stream. Each source is bounded before
  merging. Receipt time orders controller activity. Sequence breaks ties when
  an entire upload shares a receipt timestamp.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    Control,
    CorrelationAttempt,
    CorrelationBatch,
    CorrelationReservation,
    Incident,
    Inspection,
    Maintenance,
    Monitoring,
    Observation,
    Occurrence,
    Repo,
    ResultStream
  }

  @limit 100

  def load(id, now) do
    {:ok, snapshot} =
      Repo.transaction(fn ->
        Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        build(Repo.get!(ResultStream, id), now)
      end)

    snapshot
  end

  defp build(stream, now) do
    readings = measurements(stream)

    incidents =
      Repo.all(
        from i in Incident,
          where: i.stream_id == ^stream.id,
          order_by: [desc: i.opened_at, desc: i.id],
          limit: @limit,
          select:
            map(
              i,
              ~w(id condition_incident_id opening_observation_id closing_observation_id opened_at closed_at closure_reason)a
            )
      )

    ids = Enum.map(incidents, & &1.id)

    groups =
      incidents |> Enum.map(& &1.condition_incident_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    notices = notifications(ids, groups)
    by_id = Map.new(notices, &{&1.id, &1})
    notice_ids = Map.keys(by_id)
    controls = acknowledgements(ids, groups)
    windows = maintenance_windows(stream.id, now)
    attempts = attempts(notice_ids)
    batches = batches(notice_ids)
    history = stream.flapping["history"] || []
    sequences = sequence_map(stream, readings, incidents, notices, history)

    events =
      [
        measurement_events(readings, stream.flapping["timeline"] || []),
        qualification_events(stream, readings, notices),
        incident_events(incidents),
        notification_events(notices, now),
        control_events(controls),
        maintenance_events(windows, now),
        flap_events(history, sequences),
        attempt_events(attempts, by_id),
        attempt_events(batches, by_id)
      ]
      |> List.flatten()
      |> Enum.sort_by(
        fn e ->
          {DateTime.to_unix(e.at, :microsecond), Map.get(sequences, e.observation, 0), e.rank,
           e.id}
        end,
        :desc
      )

    %{
      events: events,
      omitted_suppressions: Mondek.FlapHistory.omitted(stream.id),
      readings: Map.new(readings, &{&1.id, &1}),
      bounded:
        length(history) == 20 or
          Enum.any?(
            [readings, incidents, notices, controls, windows, attempts, batches],
            &(length(&1) == @limit)
          )
    }
  end

  # Do not materialize other outputs, private diagnostic text or frozen messages.
  defp measurements(stream) do
    Repo.all(
      from o in Inspection.stream_evidence_query(stream),
        where: o.disposition == "current",
        order_by: [desc: o.received_at, desc: o.sequence, desc: o.id],
        limit: @limit,
        select: %{
          id: o.id,
          received_at: o.received_at,
          sequence: o.sequence,
          generation: o.generation,
          reading:
            type(
              fragment(
                """
                  (SELECT jsonb_build_object('health', item->>'health', 'source_at', item->>'source_at', 'summary', left(item->>'summary', 500))
                   FROM jsonb_array_elements(?->'results') AS item WHERE item->>'key' = ? LIMIT 1)
                """,
                o.payload,
                ^stream.result_key
              ),
              :map
            )
        }
    )
  end

  defp notifications(ids, groups) do
    Repo.all(
      from o in Occurrence,
        where: o.incident_id in ^ids or o.condition_incident_id in ^groups,
        order_by: [desc: o.inserted_at, desc: o.id],
        limit: @limit,
        select: %{
          id: o.id,
          kind: o.kind,
          at: o.inserted_at,
          group: o.condition_incident_id,
          observation: fragment("?->>'observation_id'", o.payload),
          health:
            fragment(
              """
              CASE WHEN ?->'requested_fact'->>'kind' = 'severity'
                   THEN ?->'requested_fact'->>'key'
                   ELSE COALESCE(?->'flapping'->>'health', ?->>'health') END
              """,
              o.payload,
              o.payload,
              o.payload,
              o.payload
            ),
          channel:
            fragment("CASE WHEN ? LIKE 'mailto:%' THEN 'Email' ELSE 'Webhook' END", o.destination),
          suppressed: o.status == "suppressed",
          policy: fragment("?->>'policy'", o.suppression)
        }
    )
  end

  defp acknowledgements(ids, groups) do
    Repo.all(
      from c in Control,
        where:
          (c.incident_id in ^ids or c.condition_incident_id in ^groups) and
            c.kind in ["acknowledgement", "acknowledgement_ended"],
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: @limit,
        select: map(c, ~w(id incident_id condition_incident_id inserted_at kind until)a)
    )
  end

  defp maintenance_windows(stream_id, now) do
    selectors = Maintenance.series_list_selectors(%{"stream_id" => stream_id})
    query = Maintenance.series_list_query(%{"status" => "all"}, now, selectors)

    Repo.all(
      from w in query,
        where: w.starts_at <= ^now or w.cancelled_at <= ^now,
        order_by: [desc: w.starts_at, desc: w.id],
        limit: @limit,
        select: map(w, ~w(id name starts_at ends_at cancelled_at inserted_at)a)
    )
  end

  defp attempts(ids) do
    Repo.all(
      from t in Attempt,
        where: t.occurrence_id in ^ids,
        order_by: [desc: t.started_at, desc: t.id],
        limit: @limit,
        select: %{
          id: t.id,
          status: t.status,
          started: t.started_at,
          finished: t.finished_at,
          notice: t.occurrence_id
        }
    )
  end

  defp batches(ids) do
    reserved =
      from r in CorrelationReservation, where: r.occurrence_id in ^ids, select: r.batch_id

    Repo.all(
      from t in CorrelationAttempt,
        join: b in CorrelationBatch,
        on: t.batch_id == b.id,
        where: b.id in subquery(reserved),
        order_by: [desc: t.started_at, desc: t.id],
        limit: @limit,
        select: %{
          id: t.id,
          status: t.status,
          started: t.started_at,
          finished: t.finished_at,
          case_id: b.case_id,
          kind: t.kind
        }
    )
  end

  defp sequence_map(stream, readings, incidents, notices, history) do
    recent = Map.new(readings, &{&1.id, &1.sequence})

    missing =
      (Enum.flat_map(incidents, &[&1.opening_observation_id, &1.closing_observation_id]) ++
         Enum.map(notices, & &1.observation) ++ Enum.map(history, & &1["observation_id"]))
      |> Enum.uniq()
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(recent, &1)))

    older =
      if missing == [],
        do: [],
        else:
          Repo.all(
            from o in Observation,
              where: o.assignment_id == ^stream.assignment_id and o.id in ^missing,
              select: {o.id, o.sequence}
          )

    Map.merge(recent, Map.new(older))
  end

  defp measurement_events(readings, intervals) do
    # Runner sequence is global, so a jump can simply be a sibling report.
    # Only flag known interruptions between retained measured intervals.
    gaps =
      for [later, earlier] <- Enum.chunk_every(intervals, 2, 1, :discard),
          DateTime.before?(Monitoring.parse!(earlier["until"]), Monitoring.parse!(later["at"])),
          into: %{},
          do: {later["at"], earlier["until"]}

    ordered = Enum.reverse(readings)

    for {reading, prev} <- Enum.zip(ordered, [nil | ordered]),
        is_nil(prev) or Map.has_key?(gaps, reading.reading["source_at"]) or
          prev.reading["health"] != reading.reading["health"] do
      event("measurements", reading.received_at, 10, reading.id, :measurement,
        observation: reading.id,
        health: reading.reading["health"],
        source: reading.reading["source_at"],
        gap: gaps[reading.reading["source_at"]],
        link: {:measurement, reading.id}
      )
    end
  end

  # Native occurrences freeze the qualified severity. Never infer earlier
  # qualification from the incident's mutable current severity.
  defp qualification_events(stream, readings, notices) do
    recorded =
      for n <- notices,
          is_nil(n.group),
          n.kind in ["firing", "update", "resolved", "flapping_recovery"],
          n.observation do
        event("incidents", n.at, 20, n.id, :qualified,
          observation: n.observation,
          health: if(n.kind == "resolved", do: "OK", else: n.health),
          link: {:notification, n.id}
        )
      end

    id = stream.sustain["effective_observation_id"]
    reading = Enum.find(readings, &(&1.id == id))

    if reading && not Enum.any?(recorded, &(&1.observation == id)) do
      [
        event("incidents", reading.received_at, 20, id, :qualified,
          observation: id,
          health: stream.sustain["effective_health"],
          link: {:measurement, id}
        )
        | recorded
      ]
    else
      recorded
    end
  end

  defp incident_events(incidents) do
    Enum.flat_map(incidents, fn i ->
      link = {:incident, i.condition_incident_id || i.id}
      opts = [link: link, shared: not is_nil(i.condition_incident_id)]

      open =
        event(
          "incidents",
          i.opened_at,
          30,
          i.id,
          :opened,
          [observation: i.opening_observation_id] ++ opts
        )

      if i.closed_at do
        [
          open,
          event(
            "incidents",
            i.closed_at,
            30,
            i.id,
            :closed,
            [observation: i.closing_observation_id, reason: i.closure_reason] ++ opts
          )
        ]
      else
        [open]
      end
    end)
  end

  defp notification_events(notices, now) do
    summaries =
      Mondek.NotificationEventInspection.for_occurrences(
        Enum.map(notices, & &1.id),
        now,
        :summary
      )

    Enum.map(notices, fn n ->
      event("notifications", n.at, 60, n.id, if(n.suppressed, do: :suppressed, else: :queued),
        observation: n.observation,
        delivery_events: Map.get(summaries, n.id, []),
        channel: n.channel,
        kind: n.kind,
        policy: n.policy,
        link: {:notification, n.id},
        shared: not is_nil(n.group)
      )
    end)
  end

  defp control_events(controls) do
    Enum.map(controls, fn c ->
      event("controls", c.inserted_at, 40, c.id, :acknowledgement,
        kind: c.kind,
        until: c.until,
        link: {:incident, c.condition_incident_id || c.incident_id},
        shared: not is_nil(c.condition_incident_id)
      )
    end)
  end

  defp maintenance_events(windows, now) do
    Enum.flat_map(windows, fn w ->
      start = Enum.max([w.starts_at, w.inserted_at], DateTime)
      stop = w.cancelled_at || w.ends_at
      opts = [name: w.name, link: {:maintenance, w.id}]

      events =
        if DateTime.before?(start, stop) and not DateTime.after?(start, now),
          do: [event("controls", start, 40, w.id, :maintenance_started, opts)],
          else: []

      if DateTime.after?(stop, now),
        do: events,
        else: [
          event(
            "controls",
            stop,
            40,
            w.id,
            if(w.cancelled_at, do: :maintenance_cancelled, else: :maintenance_ended),
            opts
          )
          | events
        ]
    end)
  end

  defp flap_events(history, sequences) do
    Enum.with_index(history, fn h, index ->
      id = h["observation_id"]
      link = if Map.has_key?(sequences, id), do: {:measurement, id}

      event("stability", Monitoring.parse!(h["at"]), 50, -index, :flap,
        kind: h["event"],
        health: h["health"],
        observation: id,
        link: link
      )
    end)
  end

  defp attempt_events(attempts, by_id) do
    Enum.map(attempts, fn t ->
      notice = by_id[t[:notice]]
      link = if t[:case_id], do: {:case, t.case_id}, else: {:notification, t.notice}

      event("notifications", t.finished || t.started, 70, t.id, :attempt,
        kind: t.status,
        started: t.started,
        channel: notice && notice.channel,
        health: if(notice && notice.kind != "resolved", do: notice.health),
        shared: notice && not is_nil(notice.group),
        link: link,
        batch: t[:kind]
      )
    end)
  end

  defp event(category, at, rank, id, type, opts) do
    Map.merge(
      %{category: category, at: at, rank: rank, id: id, type: type, observation: nil},
      Map.new(opts)
    )
  end
end
