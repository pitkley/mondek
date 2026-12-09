# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RetentionSweeper do
  @moduledoc "Runs independently committed retention steps on a separate timer."
  use GenServer
  require Logger
  import Ecto.Query
  alias Mondek.{Assignment, Conditions, Monitoring, MonitoringLoss, Occurrence, Repo}

  @batch_size 1000
  @tick 1000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    Process.send_after(self(), :sweep, @tick)
    {:ok, {@tick, @batch_size}}
  end

  @impl true
  def handle_info(:sweep, {retry, limit}) do
    {delay, next_retry, next_limit} =
      case sweep(Monitoring.now(), limit) do
        {:ok, %{more?: true}} ->
          {@tick, @tick, limit}

        {:ok, %{more?: false}} ->
          {60 * @tick, @tick, @batch_size}

        {:error, steps} ->
          Logger.warning("Retention steps rolled back: #{inspect(steps)}; retry in #{retry}ms")

          next_limit =
            if Enum.any?(steps, fn {_step, reason} ->
                 reason in [:query_canceled, :connection_unavailable]
               end),
               do: max(div(limit, 2), 1),
               else: limit

          {retry, min(2 * retry, 60 * @tick), next_limit}
      end

    Process.send_after(self(), :sweep, delay)
    {:noreply, {next_retry, next_limit}}
  end

  def sweep(at, limit \\ @batch_size) when is_integer(limit) and limit in 1..@batch_size do
    if Repo.in_transaction?(),
      do: raise(ArgumentError, "retention requires independent transactions")

    policy = Mondek.Retention.policy()
    receipt_cutoff = DateTime.add(at, -policy.receipt_days * 86_400)
    cutoff = DateTime.add(at, -policy.history_days * 86_400)

    results = [
      exhaustion: step(fn -> exhaust!(limit) end),
      sustain: step(fn -> clear_sustain!(at, limit) end),
      correlation_relationships:
        step(fn -> Mondek.CorrelationRelationships.prune!(cutoff, limit) end),
      correlation_provider_decisions:
        step(fn -> Mondek.CorrelationProviderDecisions.prune!(cutoff, limit) end),
      correlation_cases: step(fn -> Mondek.Correlations.prune!(cutoff, limit) end),
      incidents: history_step(fn -> prune_incidents!(cutoff, limit) end),
      condition_incidents: history_step(fn -> prune_conditions!(cutoff, limit) end),
      controls: history_step(fn -> prune_controls!(cutoff, limit) end),
      monitoring_incidents: history_step(fn -> MonitoringLoss.prune!(cutoff, limit) end),
      observations: prune_observations(receipt_cutoff, cutoff, limit, policy.max_observations),
      maintenance_windows: history_step(fn -> prune_windows!(cutoff, limit) end),
      maintenance_series: history_step(fn -> prune_series!(cutoff, limit) end),
      configurations: step(fn -> prune_configurations!(cutoff, limit) end)
    ]

    case for({kind, {:error, reason}} <- results, do: {kind, reason}) do
      [] ->
        {:ok,
         %{
           deleted:
             Map.new(Keyword.drop(results, [:exhaustion, :sustain]), fn {kind, {:ok, count}} ->
               {kind, count}
             end),
           more?:
             Enum.any?(Keyword.delete(results, :exhaustion), fn {_, {:ok, count}} ->
               count == limit
             end)
         }}

      errors ->
        {:error, errors}
    end
  end

  defp step(fun) do
    transaction("500ms", 2_000, fn ->
      Mondek.Maintenance.lock!(:shared)
      Mondek.Correlations.lock!(:shared)
      fun.()
    end)
  end

  defp history_step(fun) do
    step(fn ->
      MonitoringLoss.lock!()
      fun.()
    end)
  end

  defp transaction(statement_budget, timeout, fun) do
    Repo.transaction(
      fn ->
        Repo.query!(
          "SELECT set_config('statement_timeout', $1, true), set_config('lock_timeout', '150ms', true)",
          [statement_budget]
        )

        fun.()
      end,
      timeout: timeout
    )
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in [:query_canceled, :lock_not_available, :deadlock_detected] ->
          {:error, code}

        _ ->
          reraise error, __STACKTRACE__
      end

    _error in DBConnection.ConnectionError ->
      {:error, :connection_unavailable}
  end

  defp exhaust!(limit) do
    # Exhausted jobs remain a visible operator backlog instead of pretending that
    # a retry is still scheduled. Their occurrences and attempts are retained.
    candidates =
      Repo.all(
        from j in Oban.Job,
          join: o in Occurrence,
          on: fragment("?->>'occurrence_id'", j.args) == type(o.id, :string),
          where:
            j.worker == "Mondek.NotificationWorker" and j.state == "discarded" and
              o.status in ["pending", "retrying", "delivering"],
          distinct: true,
          select: fragment("?->>'occurrence_id'", j.args),
          limit: ^limit
      )

    # Operator retry creates a new job for the same immutable occurrence. Lock
    # its check before re-reading job state so an old discarded job cannot
    # exhaust a newly queued budget, including a concurrent retry request.
    assignment_ids =
      Repo.all(
        from o in Occurrence,
          join: i in Mondek.Incident,
          on: i.id == o.incident_id,
          where: o.id in ^candidates,
          select: i.assignment_id,
          distinct: true,
          order_by: i.assignment_id
      )

    Enum.each(assignment_ids, &Monitoring.lock_assignment/1)

    condition_ids =
      Repo.all(
        from o in Occurrence,
          where: o.id in ^candidates and not is_nil(o.condition_incident_id),
          select: o.condition_incident_id,
          distinct: true
      )

    Conditions.lock_ids!(condition_ids)

    # Ingestion holds assignment/condition locks before reducing monitoring
    # gaps. Keep that order while serializing exhaustion.
    MonitoringLoss.lock!()

    latest =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.NotificationWorker" and
              fragment("?->>'occurrence_id'", j.args) in ^candidates,
          distinct: fragment("?->>'occurrence_id'", j.args),
          order_by: [desc: j.id],
          select: {fragment("?->>'occurrence_id'", j.args), j.state}
      )

    exhausted = for {id, "discarded"} <- latest, do: id

    Repo.update_all(
      from(o in Occurrence,
        where: o.id in ^exhausted and o.status in ["retrying", "delivering", "pending"]
      ),
      set: [status: "exhausted"]
    )

    Repo.all(
      from o in Occurrence,
        where: o.id in ^exhausted and not is_nil(o.condition_incident_id),
        select: o.condition_incident_id,
        distinct: true
    )
    |> Enum.each(&Conditions.request_gate_wake!/1)
  end

  defp clear_sustain!(at, limit) do
    expired_sustain =
      Repo.all(
        from [s, a, r] in expired_sustain(at),
          order_by: [asc: a.id, asc: s.id],
          limit: ^limit,
          select: {s.id, a.id}
      )

    expired_sustain
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.each(&Monitoring.lock_assignment/1)

    expired_stream_ids = Enum.map(expired_sustain, &elem(&1, 0))

    expired_streams =
      from [s, a, r] in expired_sustain(at),
        where: s.id in ^expired_stream_ids,
        select: s.id

    {count, _} =
      Repo.update_all(
        from(s in Mondek.ResultStream,
          where: s.id in subquery(expired_streams),
          update: [set: [sustain: fragment("? - ARRAY['warn','crit','previous']", s.sustain)]]
        ),
        []
      )

    count
  end

  defp prune_incidents!(history_cutoff, limit) do
    # Keep unresolved incidents and unfinished/exhausted delivery work regardless
    # of age. Only terminal history is eligible for deletion.
    terminal = """
    SELECT i.id FROM incidents i WHERE i.status = 'closed' AND i.closed_at < $1 AND i.condition_incident_id IS NULL
    AND NOT EXISTS (SELECT 1 FROM correlation_memberships m WHERE m.incident_id=i.id)
    AND NOT EXISTS (SELECT 1 FROM correlation_relationships r WHERE r.subject_incident_id=i.id OR r.target_incident_id=i.id)
    AND NOT EXISTS (SELECT 1 FROM occurrences o WHERE o.incident_id=i.id AND o.status NOT IN ('delivered','superseded'))
    AND NOT EXISTS (SELECT 1 FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.incident_id=i.id AND j.state NOT IN ('completed','cancelled','discarded'))
    ORDER BY i.closed_at,i.id LIMIT $2
    """

    # Freeze the parent set before deleting children: re-evaluating a limited
    # selector between statements can otherwise select different episodes.
    terminal_ids = Repo.query!(terminal, [history_cutoff, limit]).rows |> List.flatten()

    Repo.query!(
      "DELETE FROM attempts WHERE occurrence_id IN (SELECT id FROM occurrences WHERE incident_id = ANY($1::uuid[]))",
      [terminal_ids]
    )

    Repo.query!("DELETE FROM occurrences WHERE incident_id = ANY($1::uuid[])", [terminal_ids])
    Repo.query!("DELETE FROM incidents WHERE id = ANY($1::uuid[])", [terminal_ids])
    length(terminal_ids)
  end

  defp prune_conditions!(history_cutoff, limit) do
    # A contribution's history belongs to the complete shared episode. Delete
    # only terminal groups with no unfinished delivery or active job; cascading
    # parent deletion removes the internally referenced facts/evidence together.
    terminal_conditions = """
    SELECT g.id FROM condition_incidents g WHERE g.status='closed' AND g.closed_at < $1
    AND NOT EXISTS (SELECT 1 FROM correlation_memberships m WHERE m.condition_incident_id=g.id)
    AND NOT EXISTS (SELECT 1 FROM correlation_relationships r WHERE r.subject_condition_id=g.id OR r.target_condition_id=g.id)
    AND NOT EXISTS (SELECT 1 FROM occurrences o WHERE o.condition_incident_id=g.id AND o.status NOT IN ('delivered','superseded'))
    AND NOT EXISTS (SELECT 1 FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.condition_incident_id=g.id AND j.state NOT IN ('completed','cancelled','discarded'))
    ORDER BY g.closed_at,g.id LIMIT $2
    """

    condition_ids =
      Repo.query!(terminal_conditions, [history_cutoff, limit]).rows |> List.flatten()

    Repo.query!(
      "DELETE FROM attempts WHERE occurrence_id IN (SELECT id FROM occurrences WHERE condition_incident_id = ANY($1::uuid[]))",
      [condition_ids]
    )

    Repo.query!("DELETE FROM condition_incidents WHERE id = ANY($1::uuid[])", [condition_ids])
    length(condition_ids)
  end

  defp prune_controls!(history_cutoff, limit) do
    controls =
      Repo.query!(
        """
        DELETE FROM controls WHERE id IN (SELECT id FROM controls
        WHERE condition_incident_id IS NULL AND monitoring_incident_id IS NULL AND (
          (incident_id IS NOT NULL AND inserted_at < $1
            AND NOT EXISTS (SELECT 1 FROM incidents i WHERE i.id=controls.incident_id))
          OR (incident_id IS NULL AND COALESCE(until,inserted_at) < $1))
        ORDER BY inserted_at,id LIMIT $2)
        """,
        [history_cutoff, limit]
      )

    controls.num_rows
  end

  @legacy_references """
  AND NOT EXISTS (SELECT 1 FROM occurrences n JOIN incidents i ON i.id=n.incident_id
    WHERE n.payload->>'observation_id'=observations.id::text
    AND (i.status='open' OR n.status NOT IN ('delivered','superseded')))
  AND NOT EXISTS (SELECT 1 FROM incidents i WHERE observations.id IN
    (i.opening_observation_id,i.latest_failure_observation_id,i.latest_observation_id,i.closing_observation_id))
  AND NOT EXISTS (SELECT 1 FROM condition_incidents g WHERE g.closing_observation_id=observations.id)
  AND NOT EXISTS (SELECT 1 FROM condition_facts f WHERE f.opening_observation_id=observations.id)
  AND NOT EXISTS (SELECT 1 FROM occurrence_evidence e WHERE e.observation_id=observations.id)
  AND NOT EXISTS (SELECT 1 FROM publisher_lifecycle_evidence e WHERE e.observation_id=observations.id)
  AND NOT EXISTS (SELECT 1 FROM monitoring_gaps g
    WHERE g.details->>'observation_id'=observations.id::text)
  AND NOT EXISTS (SELECT 1 FROM monitoring_incidents m, unnest(m.member_snapshot) member
    WHERE member->>'observation_id'=observations.id::text)
  AND NOT EXISTS (SELECT 1 FROM monitoring_incidents m, unnest(m.closing_evidence) evidence
    WHERE evidence->>'observation_id'=observations.id::text)
  AND NOT EXISTS (SELECT 1 FROM occurrences n
    WHERE n.monitoring_incident_id IS NOT NULL
    AND (n.payload->'member_snapshot' @> jsonb_build_array(jsonb_build_object('observation_id',observations.id::text))
      OR n.payload->'closing_evidence' @> jsonb_build_array(jsonb_build_object('observation_id',observations.id::text))))
  """

  defp prune_observations(receipt_cutoff, history_cutoff, limit, max_observations) do
    age = """
    /* retention age candidates */
    SELECT observations.id, assignment_id, received_at FROM observations WHERE received_at < $1
    AND NOT EXISTS (SELECT 1 FROM assignments a WHERE (a.retired_at IS NULL OR a.retired_at >= $2) AND observations.id::text IN
      (a.current->>'observation_id', a.current->>'confirmed_observation_id'))
    AND NOT EXISTS (SELECT 1 FROM result_streams s JOIN assignments a ON a.id=s.assignment_id WHERE (s.retired_at IS NULL OR s.retired_at >= $2) AND observations.id::text IN (s.current->>'observation_id',s.current->>'confirmed_observation_id',
      s.sustain->>'effective_observation_id', s.sustain#>>'{warn,observation_id}',
      s.sustain#>>'{crit,observation_id}', s.sustain#>>'{previous,observation_id}'))
    #{@legacy_references}
    ORDER BY received_at,id LIMIT $3
    """

    cap = """
    /* retention count candidates */
    SELECT observations.id, assignment_id, received_at FROM observations WHERE id IN (
      SELECT id FROM observations ORDER BY received_at DESC,id DESC OFFSET $3
    ) AND NOT EXISTS (SELECT 1 FROM assignments a WHERE (a.retired_at IS NULL OR a.retired_at >= $1) AND observations.id::text IN
      (a.current->>'observation_id', a.current->>'confirmed_observation_id'))
    AND NOT EXISTS (SELECT 1 FROM result_streams s JOIN assignments a ON a.id=s.assignment_id WHERE (s.retired_at IS NULL OR s.retired_at >= $1) AND observations.id::text IN (s.current->>'observation_id',s.current->>'confirmed_observation_id',
      s.sustain->>'effective_observation_id', s.sustain#>>'{warn,observation_id}',
      s.sustain#>>'{crit,observation_id}', s.sustain#>>'{previous,observation_id}'))
    #{@legacy_references}
    ORDER BY received_at,id LIMIT $2
    """

    with {:ok, aged} <-
           prune_receipts(age, [receipt_cutoff, history_cutoff, limit], history_cutoff),
         {:ok, capped} <-
           prune_capped_receipts(cap, history_cutoff, limit - aged, max_observations) do
      {:ok, aged + capped}
    end
  end

  defp prune_capped_receipts(_query, _cutoff, 0, _max), do: {:ok, 0}

  defp prune_capped_receipts(query, cutoff, limit, max),
    do: prune_receipts(query, [cutoff, limit, max], cutoff)

  defp prune_receipts(query, params, cutoff) do
    case transaction("10s", 12_000, fn -> Repo.query!(query, params).rows end) do
      {:ok, []} ->
        {:ok, 0}

      {:ok, candidates} ->
        step(fn ->
          assignment_ids = Enum.map(candidates, fn [_id, assignment_id, _at] -> assignment_id end)

          Repo.all(
            from a in Assignment,
              where: a.id in ^assignment_ids,
              order_by: a.id,
              select: a.id,
              lock: "FOR UPDATE"
          )

          MonitoringLoss.lock!()
          [ids, assignments, receipt_times] = Enum.zip_with(candidates, & &1)

          # READ COMMITTED supplies a new snapshot after the assignment and loss
          # fences. A candidate from the unlocked scan is only a hint.
          Repo.query!(
            """
            WITH protected(id) AS MATERIALIZED (#{protected_receipts("$4")})
            DELETE FROM observations o
            USING unnest($1::uuid[], $2::text[], $3::timestamp[]) candidate(id, assignment_id, received_at)
            WHERE (o.id, o.assignment_id, o.received_at) = (candidate.id, candidate.assignment_id, candidate.received_at)
            AND o.id::text NOT IN (SELECT id FROM protected WHERE id IS NOT NULL)
            """,
            [ids, assignments, receipt_times, cutoff]
          ).num_rows
        end)

      error ->
        error
    end
  end

  # Preserve textual equality for JSON references, including legacy values
  # that cannot be cast to UUIDs. The two monitoring payload arrays only match
  # JSON objects with a top-level string observation_id.
  defp protected_receipts(history_cutoff) do
    """
    SELECT ref.id FROM assignments a
    CROSS JOIN LATERAL (VALUES (a.current->>'observation_id'), (a.current->>'confirmed_observation_id')) ref(id)
    WHERE a.retired_at IS NULL OR a.retired_at >= #{history_cutoff}
    UNION ALL
    SELECT ref.id FROM result_streams s
    CROSS JOIN LATERAL (VALUES (s.current->>'observation_id'), (s.current->>'confirmed_observation_id'),
      (s.sustain->>'effective_observation_id'), (s.sustain#>>'{warn,observation_id}'),
      (s.sustain#>>'{crit,observation_id}'), (s.sustain#>>'{previous,observation_id}')) ref(id)
    WHERE s.retired_at IS NULL OR s.retired_at >= #{history_cutoff}
    UNION ALL
    SELECT n.payload->>'observation_id' FROM occurrences n JOIN incidents i ON i.id=n.incident_id
    WHERE i.status='open' OR n.status NOT IN ('delivered','superseded')
    UNION ALL
    SELECT ref.id::text FROM incidents i
    CROSS JOIN LATERAL (VALUES (i.opening_observation_id), (i.latest_failure_observation_id),
      (i.latest_observation_id), (i.closing_observation_id)) ref(id)
    UNION ALL
    SELECT closing_observation_id::text FROM condition_incidents
    UNION ALL
    SELECT opening_observation_id::text FROM condition_facts
    UNION ALL
    SELECT observation_id::text FROM occurrence_evidence
    UNION ALL
    SELECT observation_id::text FROM publisher_lifecycle_evidence
    UNION ALL
    SELECT details->>'observation_id' FROM monitoring_gaps
    UNION ALL
    SELECT ref->>'observation_id' FROM monitoring_incidents m,
      unnest(m.member_snapshot || m.closing_evidence) ref
    UNION ALL
    SELECT ref->>'observation_id' FROM occurrences n
    CROSS JOIN LATERAL (VALUES (n.payload->'member_snapshot'), (n.payload->'closing_evidence')) evidence(items)
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE WHEN jsonb_typeof(evidence.items) = 'array' THEN evidence.items ELSE '[]'::jsonb END
    ) ref
    WHERE n.monitoring_incident_id IS NOT NULL AND jsonb_typeof(ref->'observation_id') = 'string'
    """
  end

  defp monitoring_maintenance_match do
    """
    EXISTS (
      SELECT 1 FROM (
        SELECT details FROM monitoring_gaps
        UNION ALL
        SELECT unnest(member_snapshot) AS details FROM monitoring_incidents
        UNION ALL
        SELECT jsonb_array_elements(payload->'member_snapshot') AS details
          FROM occurrences WHERE monitoring_incident_id IS NOT NULL
      ) evidence
      WHERE maintenance_selections_match(
        CASE WHEN w.scope='selection' THEN w.selections ELSE ARRAY[
          jsonb_build_object('scope',w.scope,'assignment_id',w.assignment_id,
            'source_id',w.source_id,'environment',w.environment,
            'target_kind',w.target_kind,'target_key',w.target_key)] END,
        evidence.details->>'assignment_id',evidence.details->>'source_id',
        evidence.details->>'source_key',
        evidence.details->>'environment',evidence.details->'target'->>'kind',
        evidence.details->'target'->>'key')
    )
    """
  end

  defp prune_windows!(history_cutoff, limit) do
    # Retain the audit while an incident in scope could need it.
    windows =
      Repo.query!(
        """
        DELETE FROM maintenance_windows WHERE id IN (SELECT w.id FROM maintenance_windows w
        WHERE (w.series_id IS NULL OR (w.revision=1 AND EXISTS (
            SELECT 1 FROM maintenance_series ms WHERE ms.id=w.series_id
              AND ms.next_index IS NOT NULL AND ms.generation_stopped_at IS NULL
          ))) AND COALESCE(w.cancelled_at,w.ends_at) < $1
          AND NOT EXISTS (
            SELECT 1 FROM incidents i
            JOIN assignments a ON a.id=i.assignment_id
            LEFT JOIN result_streams s ON s.id=i.stream_id
            WHERE (w.scope='check' AND w.assignment_id=a.id)
              OR (w.scope='target' AND w.source_id=a.source_id
                AND w.environment IS NOT DISTINCT FROM i.environment
                AND w.target_kind=s.target->>'kind' AND w.target_key=s.target->>'key')
              OR (w.scope='selection' AND maintenance_selections_match(w.selections,a.id,a.source_id,a.source_key,i.environment,s.target->>'kind',s.target->>'key'))
          )
          AND NOT (#{monitoring_maintenance_match()})
        ORDER BY w.ends_at,w.id LIMIT $2)
        """,
        [history_cutoff, limit]
      )

    windows.num_rows
  end

  defp prune_series!(history_cutoff, limit) do
    # Finished series retain their remaining dates until every child qualifies.
    # An open rule (including a blocked one) and its exceptions stay inspectable.
    series =
      Repo.query!(
        """
        DELETE FROM maintenance_series WHERE id IN (SELECT ms.id FROM maintenance_series ms
        WHERE (ms.next_index IS NULL OR ms.generation_stopped_at < $1)
        AND NOT EXISTS (
          SELECT 1 FROM managed_maintenance_schedules managed WHERE managed.series_id=ms.id AND managed.active
        )
        AND NOT EXISTS (
          SELECT 1 FROM maintenance_windows w WHERE w.series_id=ms.id
            AND COALESCE(w.cancelled_at,w.ends_at) >= $1
        ) AND NOT EXISTS (
          SELECT 1 FROM maintenance_windows w
          JOIN incidents i ON true
          JOIN assignments a ON a.id=i.assignment_id
          LEFT JOIN result_streams s ON s.id=i.stream_id
          WHERE w.series_id=ms.id AND (
            (w.scope='check' AND w.assignment_id=a.id)
            OR (w.scope='target' AND w.source_id=a.source_id
              AND w.environment IS NOT DISTINCT FROM i.environment
              AND w.target_kind=s.target->>'kind' AND w.target_key=s.target->>'key')
            OR (w.scope='selection' AND maintenance_selections_match(w.selections,a.id,a.source_id,a.source_key,i.environment,s.target->>'kind',s.target->>'key'))
          )
        )
        AND NOT EXISTS (
          SELECT 1 FROM maintenance_windows w
          WHERE w.series_id=ms.id AND (#{monitoring_maintenance_match()})
        )
        ORDER BY ms.id LIMIT $2)
        """,
        [history_cutoff, limit]
      )

    series.num_rows
  end

  defp prune_configurations!(history_cutoff, limit) do
    # Configuration records needed by any receipt or current authority are kept;
    # abandoned saved revisions retain the last 20 per fixed assignment.
    configurations =
      Repo.query!(
        """
        DELETE FROM configurations WHERE id IN (SELECT c.id FROM configurations c WHERE c.saved_at < $1
        AND c.id NOT IN (SELECT id FROM (SELECT id, row_number() OVER (PARTITION BY assignment_id ORDER BY generation DESC) AS n FROM configurations) ranked WHERE n <= 20)
        AND NOT EXISTS (SELECT 1 FROM observations o WHERE o.assignment_id=c.assignment_id AND o.generation=c.generation)
        AND NOT EXISTS (SELECT 1 FROM assignments a WHERE a.id=c.assignment_id AND a.retired_at IS NULL AND c.generation IN (a.desired_generation,a.authorized_generation,a.active_generation,a.observed_generation))
        ORDER BY c.saved_at,c.id LIMIT $2)
        """,
        [history_cutoff, limit]
      )

    configurations.num_rows
  end

  defp expired_sustain(at) do
    from s in Mondek.ResultStream,
      join: a in Mondek.Assignment,
      on: a.id == s.assignment_id,
      left_join: r in Mondek.Runner,
      on: r.id == a.runner_id,
      where: fragment("(?->'previous') IS NOT NULL", s.sustain),
      where:
        not is_nil(s.retired_at) or not is_nil(a.retired_at) or
          fragment("?->>'session_id' IS DISTINCT FROM ?::text", s.sustain, r.session_id) or
          fragment(
            "?->>'generation' IS DISTINCT FROM ?::text",
            s.sustain,
            a.authorized_generation
          ) or
          fragment(
            "(? #>> '{previous,expires_at}')::timestamp <= ?",
            s.sustain,
            type(^at, :utc_datetime_usec)
          )
  end
end
