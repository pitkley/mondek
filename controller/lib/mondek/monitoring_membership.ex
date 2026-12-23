# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringInterruption do
  use Ecto.Schema
  @primary_key {:gap_id, Ecto.UUID, autogenerate: false}
  schema "monitoring_interruptions" do
    field :incident_id, Ecto.UUID
    field :member, :map
    field :evidence, :map
  end
end

defmodule Mondek.MonitoringNoticeMember do
  use Ecto.Schema
  @primary_key false
  schema "monitoring_notice_members" do
    field :occurrence_id, Ecto.UUID, primary_key: true
    field :gap_id, Ecto.UUID, primary_key: true
    field :position, :integer
  end
end

defmodule Mondek.MonitoringMembership do
  @moduledoc """
  Durable loss membership. Call writers under the monitoring-loss lock.
  A live gap is disposable. Its identity and the scope of each message
  survive until retention deletes the episode.
  """
  import Ecto.Query

  alias Mondek.{
    MonitoringInterruption,
    MonitoringNoticeMember,
    NotificationOwnership,
    Occurrence,
    Repo
  }

  @doc false
  def member(g),
    do:
      Map.merge(g.details, %{
        "since_at" => Mondek.Monitoring.iso(g.since_at),
        "ready_at" => Mondek.Monitoring.iso(g.ready_at)
      })

  def admit!(incident, query, ids) do
    rows =
      Repo.all(from g in query, where: g.identity in ^ids)
      |> Enum.map(fn gap ->
        %{
          incident_id: incident.id,
          gap_id: gap.identity,
          member: member(gap)
        }
      end)

    insert(MonitoringInterruption, rows, on_conflict: :nothing)
  end

  def link!(id, ids, scope \\ :batch) do
    rows =
      Enum.with_index(ids, 1)
      |> Enum.map(fn {gap, n} ->
        %{occurrence_id: id, gap_id: gap, position: if(scope == :batch, do: n)}
      end)

    insert(MonitoringNoticeMember, rows)
  end

  defp insert(schema, rows, opts \\ []) do
    rows |> Enum.chunk_every(1000) |> Enum.each(&Repo.insert_all(schema, &1, opts))
  end

  def live(query, notice) do
    members =
      from m in MonitoringNoticeMember, where: m.occurrence_id == ^notice.id, select: m.gap_id

    from g in query,
      where:
        g.identity in subquery(members) or
          (g.notice_revision == ^notice.attention_revision and not exists(subquery(members)))
  end

  def named_ids(notice) do
    Repo.all(
      from m in MonitoringNoticeMember,
        where: m.occurrence_id == ^notice.id and not is_nil(m.position),
        order_by: m.position,
        select: m.gap_id
    )
  end

  # Only explicit membership can authorize a split. Legacy revisions
  # remain usable as retry gates, never as proof of the original scope.
  def groups(query, pending) do
    ids = Enum.map(pending, & &1.id)

    Repo.all(
      from g in query,
        join: m in MonitoringNoticeMember,
        on: m.gap_id == g.identity,
        where: m.occurrence_id in ^ids,
        select: {m.occurrence_id, m.gap_id}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # The owner lock serializes changes. Point at the obligation so message
  # refreshes follow it, but a manual retry cannot displace a newer opening.
  def open!(notice) do
    Repo.query!(
      """
      INSERT INTO monitoring_openings (incident_id, destination_identity, obligation_id)
      VALUES ($1, $2, $3)
      ON CONFLICT (incident_id, destination_identity)
      DO UPDATE SET obligation_id = EXCLUDED.obligation_id
      """,
      [
        Ecto.UUID.dump!(notice.monitoring_incident_id),
        NotificationOwnership.key(notice),
        Ecto.UUID.dump!(notice.obligation_id)
      ]
    )
  end

  def coalesce(incident, target, at) do
    key = NotificationOwnership.key(target)

    Repo.one(
      from o in Occurrence,
        join: opening in "monitoring_openings",
        on: opening.obligation_id == o.obligation_id,
        where: is_nil(o.projection),
        where:
          opening.incident_id == type(^incident.id, Ecto.UUID) and
            opening.destination_identity == ^key,
        where: o.status not in ["superseded", "exhausted", "expired"],
        where: is_nil(o.transport_expires_at) or o.transport_expires_at > ^at,
        where:
          fragment(
            "EXISTS (SELECT FROM monitoring_notice_members m WHERE m.occurrence_id=?)",
            o.id
          ),
        select: o.id
    )
  end

  # A coalesced link can gate a live opening, but it never established
  # terminal ownership. Drop ended interruptions with no remaining claim.
  def discard_ended!(incident, ids) do
    scope = from i in MonitoringInterruption, where: i.incident_id == ^incident.id
    ended = if ids == :all, do: scope, else: from(i in scope, where: i.gap_id in ^ids)

    {_, dropped} =
      Repo.delete_all(
        from i in ended,
          select: i.gap_id,
          where:
            fragment(
              """
              NOT EXISTS (
                SELECT FROM monitoring_notice_members m JOIN occurrences o ON o.id=m.occurrence_id
                WHERE m.gap_id=? AND m.position IS NOT NULL AND
                  (o.status NOT IN ('superseded','expired') OR EXISTS (SELECT FROM attempts WHERE occurrence_id=o.id))
              )
              """,
              i.gap_id
            )
      )

    # A gap added only for gating must not grow the opening event forever.
    # A refresh or split creates a second message link and renders that gap,
    # so preserve its identity even when the new message is later superseded.
    if dropped != [] do
      Repo.query!(
        """
        DELETE FROM notification_event_facts f
        WHERE f.reason='coalesced_member' AND f.native_id=ANY($1::text[])
          AND NOT EXISTS (
            SELECT FROM notification_event_messages WHERE fact_id=f.id OFFSET 1
          )
        """,
        [dropped]
      )
    end
  end

  def retire_empty!(incident, ids) do
    # Exhausted work has no remaining worker to retire it.
    {_, retired} =
      Repo.update_all(
        from(o in Occurrence,
          select: o.id,
          where: is_nil(o.projection),
          where:
            o.monitoring_incident_id == ^incident.id and o.kind == "firing" and
              o.status in ["pending", "retrying", "delivering", "exhausted"],
          where:
            fragment(
              """
              NOT EXISTS (SELECT FROM monitoring_notice_members m WHERE m.occurrence_id=? AND m.gap_id=ANY(?))
              AND (EXISTS (SELECT FROM monitoring_notice_members m WHERE m.occurrence_id=?)
                OR NOT EXISTS (SELECT FROM monitoring_gaps g WHERE g.identity=ANY(?) AND g.notice_revision=?))
              """,
              o.id,
              type(^ids, {:array, Ecto.UUID}),
              o.id,
              type(^ids, {:array, Ecto.UUID}),
              o.attention_revision
            )
        ),
        set: [status: "superseded"]
      )

    # Earlier recoveries were retained while the last member was still live.
    if retired != [] do
      ended =
        Repo.all(
          from m in MonitoringNoticeMember,
            where: m.occurrence_id in ^retired and not is_nil(m.position),
            select: m.gap_id
        )

      discard_ended!(incident, ended)
    end
  end

  def record_restoration!(gap, evidence) do
    evidence = Map.put(evidence, "since_at", Mondek.Monitoring.iso(gap.since_at))

    Repo.update_all(
      from(i in MonitoringInterruption, where: i.gap_id == ^gap.identity and is_nil(i.evidence)),
      set: [evidence: evidence]
    )
  end

  @doc "Classify an ended interruption from its own evidence under the loss lock."
  def terminal_kind(id) do
    restored =
      Repo.exists?(
        from i in MonitoringInterruption, where: i.gap_id == ^id and not is_nil(i.evidence)
      )

    if restored, do: "monitoring_restored", else: "withdrawal"
  end

  def last_legacy_attempt(incident, target) do
    Repo.one(
      from o in NotificationOwnership.for_recipient(Occurrence, NotificationOwnership.key(target)),
        where: o.monitoring_incident_id == ^incident.id and o.kind == "firing",
        where: fragment("EXISTS (SELECT FROM attempts WHERE occurrence_id=?)", o.id),
        where:
          fragment(
            "NOT EXISTS (SELECT FROM monitoring_notice_members WHERE occurrence_id=?)",
            o.id
          ),
        order_by: [desc: o.attention_revision, desc: o.inserted_at, desc: o.id],
        limit: 1,
        select: map(o, [:payload])
    )
  end

  # Only fetch display data for the bounded preview. Keep all identities
  # for the terminal links, including interruptions outside that preview.
  def attempted(incident, target, limit) do
    query =
      from(
        o in NotificationOwnership.for_recipient(Occurrence, NotificationOwnership.key(target)),
        join: m in MonitoringNoticeMember,
        on: m.occurrence_id == o.id,
        join: i in MonitoringInterruption,
        on: i.gap_id == m.gap_id and i.incident_id == o.monitoring_incident_id,
        where:
          o.monitoring_incident_id == ^incident.id and o.kind == "firing" and
            not is_nil(m.position),
        where: fragment("EXISTS (SELECT FROM attempts WHERE occurrence_id=?)", o.id),
        order_by: [o.attention_revision, m.position]
      )

    scope = Repo.all(from [_, m, i] in query, select: {m.gap_id, not is_nil(i.evidence)})
    ids = Enum.map(scope, &elem(&1, 0)) |> Enum.uniq()

    preview =
      Repo.all(
        from [o, m, i] in query,
          limit: ^limit,
          select:
            {fragment(
               "coalesce(?->'member_snapshot'->(? - 1), ?)",
               o.payload,
               m.position,
               i.member
             ), i.evidence}
      )

    {members, evidence} = Enum.unzip(preview)
    %{ids: ids, restored?: Enum.all?(scope, &elem(&1, 1)), members: members, evidence: evidence}
  end
end
