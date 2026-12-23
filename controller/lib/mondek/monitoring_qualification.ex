# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringQualification do
  @moduledoc """
  Stage interruptions in independent transactions. The native event and
  policy revision are frozen. Reacquire owner and recipient guards and
  evaluate live controls anew for every page. The live worker advances its
  durable cursor atomically with each page. Explicit replay starts at the
  beginning and reuses obligations by interruption and endpoint.
  """
  import Ecto.Query

  alias Mondek.{
    CorrelationCredit,
    MonitoringDispatch,
    MonitoringNoticeMember,
    NotificationObligation,
    NotificationQualification,
    NotificationStagingWorker,
    Occurrence,
    Repo
  }

  @messages_per_page 32

  def stage(event, transaction, stage_locked) do
    case Repo.query!(
           """
           SELECT w.owner_id::text, w.policy_revision, w.evidence, s.endpoints
           FROM notification_decision_work w
           JOIN notification_policy_snapshots s ON s.revision=w.policy_revision
           WHERE w.event_id=$1 AND w.kind='monitoring'
           """,
           [Ecto.UUID.dump!(event)]
         ).rows do
      [[owner, revision, %{"facts" => [_ | _] = facts} = evidence, endpoints]] ->
        if Repo.in_transaction?(),
          do: raise(ArgumentError, "Staging interruptions requires independent transactions")

        total = length(facts)
        size = max(1, div(@messages_per_page, max(1, map_size(endpoints))))

        facts
        |> Enum.sort_by(& &1["id"])
        |> Enum.chunk_every(size)
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {page, index}, {:ok, acc} ->
          snapshot = [["monitoring", owner, revision, %{evidence | "facts" => page}]]

          stage = fn c ->
            rows = stage_locked.(c)
            if c.live and (index + 1) * size >= total, do: MonitoringDispatch.ready!(event)
            rows
          end

          case transaction.(event, nil, stage, snapshot) do
            {:ok, rows} -> {:cont, {:ok, Enum.reverse(rows, acc)}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, rows} -> {:ok, Enum.reverse(rows)}
          error -> error
        end

      _ ->
        transaction.(event, nil, stage_locked, nil)
    end
  end

  # Evidence is immutable and already sorted by interruption ID at capture.
  # Fetch only one slice, without shipping the whole outage for each job.
  def stage_page(event, job, transaction, stage_locked) do
    id = Ecto.UUID.dump!(event)

    case Repo.query!(
           """
           WITH page AS (
             SELECT w.*, j.queue, (j.args->>'terminal')::boolean AS prior_terminal,
               CASE WHEN j.queue='monitoring_staging_immediate' AND w.staging_offset=0 AND jsonb_array_length(evidence->'facts')>$3::int
               THEN 1 ELSE greatest(1,$3::int / greatest(1,(SELECT count(*)::int FROM jsonb_object_keys(s.endpoints)))) END AS page_size
             FROM notification_decision_work w
             JOIN notification_policy_snapshots s ON s.revision=w.policy_revision
             JOIN oban_jobs j ON j.id=w.staging_job
             WHERE w.event_id=$1 AND w.staging_job=$2 AND w.kind='monitoring'
           )
           SELECT owner_id::text, policy_revision, queue, prior_terminal, staging_offset,
             coalesce(staging_pass_version, staging_version), jsonb_array_length(evidence->'facts'),
             evidence - 'facts',
             jsonb_path_query_array(evidence->'facts', '$[$first to $last]',
               jsonb_build_object('first',staging_offset,'last',staging_offset+page_size-1))
           FROM page
           """,
           [id, job, @messages_per_page]
         ).rows do
      [] ->
        {:ok, :obsolete}

      [[owner, revision, queue, prior_terminal, offset, version, total, evidence, facts]] ->
        snapshot = [["monitoring", owner, revision, Map.put(evidence, "facts", facts)]]

        stage = fn c ->
          # A rescued job may race its original worker. Fence after taking
          # the native lock, before writing either obligations or a successor.
          case Repo.query!(
                 """
                 SELECT staging_version FROM notification_decision_work
                 WHERE event_id=$1 AND staging_job=$2 FOR UPDATE
                 """,
                 [id, job]
               ).rows do
            [] ->
              :obsolete

            [[current]] when c.live ->
              rows = stage_locked.(c)
              next = offset + length(facts)

              cond do
                offset > 0 and prior_terminal != true and c.terminal ->
                  # Only the one-way open -> closed transition can rewind.
                  # Revisit the prefix so all terminal members leave together.
                  NotificationStagingWorker.schedule!(event, queue, 0, nil)

                next < total ->
                  early =
                    queue == "monitoring_staging_immediate" and not c.terminal and
                      MonitoringDispatch.early!(event, rows, offset, next)

                  NotificationStagingWorker.schedule!(
                    event,
                    queue,
                    next,
                    version,
                    c.terminal,
                    early
                  )

                true ->
                  # Never make eligibility depend on a quiet period. Admission
                  # rechecks every staged member before transport.
                  MonitoringDispatch.ready!(event)

                  if current != version,
                    do: NotificationStagingWorker.schedule!(event, queue, 0, nil),
                    else: complete!(id)
              end

            [[_]] ->
              complete!(id)
          end
        end

        transaction.(event, nil, stage, snapshot)
    end
  end

  defp complete!(id) do
    Repo.query!(
      "UPDATE notification_decision_work SET staging_job=NULL, staging_offset=0, staging_pass_version=NULL WHERE event_id=$1",
      [id]
    )

    :ok
  end

  @doc """
  Under the monitoring and recipient guards, persist one page of live
  interruption openings or closures. The obligation key excludes the recipient, so
  neither adoption nor a changed grant can mint another credit.
  """
  def reserve_page(%{kind: "monitoring", live: true}, []), do: []

  def reserve_page(%{kind: "monitoring", live: true} = c, candidates) do
    candidates = Enum.uniq_by(candidates, fn {p, _} -> key(p) end)
    facts = Enum.uniq(for {p, _} <- candidates, do: p["fact"])
    endpoints = Enum.uniq(for {p, _} <- candidates, do: p["endpoint"])
    [{%{"purpose" => purpose}, _} | _] = candidates
    prior = existing(c.owner, facts, endpoints, purpose)
    pending = Enum.reject(candidates, fn {p, _} -> Map.has_key?(prior, key(p)) end)

    attempted =
      if pending == [] or purpose == "closure",
        do: MapSet.new(),
        else: legacy_attempts(c.owner, facts, endpoints)

    new =
      for {p, target} <- pending, key(p) not in attempted do
        NotificationQualification.build(c, p, target, nil)
        |> Map.put(
          :transport_expires_at,
          if(is_nil(p["body"]), do: Mondek.NotificationDelivery.transport_deadline(c.at))
        )
        |> Map.take(Occurrence.__schema__(:fields))
      end

    rows = Map.merge(prior, insert(new))

    for {p, _} <- candidates,
        row = rows[key(p)],
        row && row.projection && row.projection["recipient"] == p["recipient"],
        do: row
  end

  defp key(%{"fact" => id, "key" => id, "endpoint" => endpoint}),
    do: {id, endpoint}

  defp existing(owner, facts, endpoints, purpose) do
    Repo.all(
      from n in NotificationObligation,
        join: o in Occurrence,
        on: o.obligation_id == n.id,
        where:
          n.owner_kind == "monitoring" and n.owner_id == ^owner and n.purpose == ^purpose and
            n.evidence_key in ^facts and n.destination_identity in ^endpoints,
        distinct: [n.evidence_key, n.destination_identity],
        order_by: [desc: o.message_version],
        select: {{n.evidence_key, n.destination_identity}, o}
    )
    |> Map.new()
  end

  # Legacy notices span multiple gaps. Look up only the indexed page
  # memberships, then check both direct and exact-case attempt receipts.
  @doc false
  def legacy_attempts(owner, facts, endpoints) do
    Repo.query!(
      """
      WITH members AS MATERIALIZED (
        SELECT gap_id, occurrence_id FROM monitoring_notice_members WHERE gap_id = ANY($1::uuid[])
      )
      SELECT DISTINCT m.gap_id::text, dest
      FROM members m
      JOIN occurrences o ON o.id=m.occurrence_id
      JOIN notification_obligations n ON n.id=o.obligation_id
      CROSS JOIN unnest($2::text[]) dest
      WHERE o.projection IS NULL AND n.owner_kind='monitoring' AND n.owner_id=$3
        AND (n.destination_identity=dest OR EXISTS (
          SELECT FROM notification_endpoint_aliases x JOIN notification_endpoint_aliases y USING(identity)
          WHERE x.destination_identity=n.destination_identity AND y.destination_identity=dest))
        AND (EXISTS (SELECT FROM attempts WHERE occurrence_id=o.id)
          OR EXISTS (SELECT FROM correlation_reservations r JOIN correlation_attempts t USING(batch_id)
            WHERE r.occurrence_id=o.id AND t.kind='failure'))
      """,
      [Enum.map(facts, &Ecto.UUID.dump!/1), endpoints, Ecto.UUID.dump!(owner)]
    ).rows
    |> MapSet.new(fn [id, endpoint] -> {id, endpoint} end)
  end

  defp insert([]), do: %{}

  defp insert(attrs) do
    # The named-message trigger supplies the obligation ID. Return persisted
    # rows for dispatch, independent of the order of RETURNING.
    {count, rows} = Repo.insert_all(Occurrence, attrs, returning: true)
    limit = Application.get_env(:mondek, :notification_max_attempts, 100)

    members =
      for o <- rows,
          o.kind == "firing",
          do: %{occurrence_id: o.id, gap_id: o.projection["fact"], position: 1}

    credits = for o <- rows, do: %{occurrence_id: o.id, epoch: 1, limit: limit, spent: 0}
    Repo.insert_all(MonitoringNoticeMember, members)
    {^count, _} = Repo.insert_all(CorrelationCredit, credits)
    Map.new(rows, &{key(&1.projection), &1})
  end
end
