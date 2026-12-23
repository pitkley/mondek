# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringQualification do
  @moduledoc """
  Stage interruptions in independent transactions. The native event and
  policy revision are frozen. Reacquire owner and recipient guards and
  evaluate live controls anew for every page. A failed page can leave an
  earlier page committed, so replay always starts at the beginning and
  reuses existing obligations by interruption and endpoint.
  """
  import Ecto.Query

  alias Mondek.{
    CorrelationCredit,
    MonitoringNoticeMember,
    NotificationObligation,
    NotificationQualification,
    Occurrence,
    Repo,
    RoutedNotificationWorker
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

        size = max(1, div(@messages_per_page, max(1, map_size(endpoints))))

        facts
        |> Enum.sort_by(& &1["id"])
        |> Enum.chunk_every(size)
        |> Enum.reduce_while({:ok, []}, fn page, {:ok, acc} ->
          snapshot = [["monitoring", owner, revision, %{evidence | "facts" => page}]]

          case transaction.(event, nil, stage_locked, snapshot) do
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

  @doc """
  Under the monitoring and recipient guards, persist one page of live
  interruption openings. The obligation key excludes the recipient, so
  neither adoption nor a changed grant can mint another credit.
  """
  def reserve_page(%{kind: "monitoring", live: true}, []), do: []

  def reserve_page(%{kind: "monitoring", live: true} = c, candidates) do
    candidates = Enum.uniq_by(candidates, fn {p, _} -> key(p) end)
    facts = Enum.uniq(for {p, _} <- candidates, do: p["fact"])
    endpoints = Enum.uniq(for {p, _} <- candidates, do: p["endpoint"])
    prior = existing(c.owner, facts, endpoints)
    pending = Enum.reject(candidates, fn {p, _} -> Map.has_key?(prior, key(p)) end)

    attempted =
      if pending == [], do: MapSet.new(), else: legacy_attempts(c.owner, facts, endpoints)

    new =
      for {p, target} <- pending, key(p) not in attempted do
        NotificationQualification.build(c, p, target, nil)
        |> Map.take(Occurrence.__schema__(:fields))
      end

    rows = Map.merge(prior, insert(new))

    for {p, _} <- candidates,
        row = rows[key(p)],
        row && row.projection && row.projection["recipient"] == p["recipient"],
        do: row
  end

  defp key(%{"purpose" => "failure", "fact" => id, "key" => id, "endpoint" => endpoint}),
    do: {id, endpoint}

  defp existing(owner, facts, endpoints) do
    Repo.all(
      from n in NotificationObligation,
        join: o in Occurrence,
        on: o.obligation_id == n.id,
        where:
          n.owner_kind == "monitoring" and n.owner_id == ^owner and n.purpose == "failure" and
            n.evidence_key in ^facts and n.destination_identity in ^endpoints,
        distinct: [n.evidence_key, n.destination_identity],
        order_by: [desc: o.message_version],
        select: {{n.evidence_key, n.destination_identity}, o}
    )
    |> Map.new()
  end

  # Legacy notices span multiple gaps. Look up only the indexed page
  # memberships, then check both direct and exact-case attempt receipts.
  defp legacy_attempts(owner, facts, endpoints) do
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
    members = for o <- rows, do: %{occurrence_id: o.id, gap_id: o.projection["fact"], position: 1}
    credits = for o <- rows, do: %{occurrence_id: o.id, epoch: 1, limit: limit, spent: 0}
    {^count, _} = Repo.insert_all(MonitoringNoticeMember, members)
    {^count, _} = Repo.insert_all(CorrelationCredit, credits)
    ^count = rows |> Enum.map(&RoutedNotificationWorker.job/1) |> Oban.insert_all() |> length()
    Map.new(rows, &{key(&1.projection), &1})
  end
end
