# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextReassessment do
  @moduledoc """
  Local change cursor for a failure episode. The event owns the frozen facts,
  supporter generations and grants. Expiry never inserts a synthetic observation
  or requeues native delivery. Existing omissions can wake staging after provider withdrawal.
  """
  alias Mondek.Repo
  require Repo

  def pin!(kind, owner, %{context_grants: grants} = evidence) when map_size(grants) > 0 do
    episode = if kind == "individual", do: evidence.incident_id, else: owner

    scopes =
      for f <- evidence.facts,
          kind == "condition" or f.severity in ["WARN", "CRIT"],
          Enum.any?(f.supporters, &(&1.context_fingerprint && Map.has_key?(grants, &1.id))),
          do: if(kind == "condition", do: f.id, else: f.severity)

    if episode && scopes != [] do
      Repo.cached_query!(
        """
        INSERT INTO context_reassessments(kind, episode_id, event_id, scope)
        SELECT $1,$2,$3,unnest($4::text[]) ON CONFLICT (kind,episode_id,scope) DO NOTHING
        """,
        [kind, Ecto.UUID.dump!(episode), Ecto.UUID.dump!(evidence.event_id), scopes]
      )
    end
  end

  def pin!(_, _, _), do: :ok

  # Native support can end without a value transition, including a measured
  # recovery reporting exactly the same context. A returning contribution has
  # a new identity and cannot substitute for this pin.
  def support_changed!(incident, health \\ nil, impacts \\ []) do
    previous = Enum.map(incident.impacts, & &1["key"])
    changes = (previous -- impacts) ++ (impacts -- previous)
    severities = if health == incident.health, do: [], else: [incident.health, health]

    changed =
      Repo.cached_query!(
        """
        WITH updated AS (
        UPDATE context_reassessments r
        SET revision=r.revision+1, changed_at=clock_timestamp() AT TIME ZONE 'UTC'
        FROM notification_decision_work w, condition_facts fact
        WHERE r.kind='condition' AND r.episode_id=$1 AND w.event_id=r.event_id
          AND fact.condition_incident_id=r.episode_id AND fact.id::text=r.scope AND fact.ended_at IS NULL
          AND ((fact.kind='severity' AND fact.key=ANY($4::text[])) OR
               (fact.kind='impact' AND fact.key=ANY($5::text[])))
          AND w.evidence->'context_grants' ? $2
          AND EXISTS (SELECT FROM jsonb_array_elements(w.evidence->'facts') f
            WHERE f->>'id'=r.scope
            AND f->'supporters' @> jsonb_build_array(jsonb_build_object('incident_id', $3::text)))
        )
        SELECT $1::uuid WHERE EXISTS (SELECT FROM notification_choice_scopes WHERE kind='condition' AND episode=$1 AND retired_at IS NULL)
        """,
        [
          Ecto.UUID.dump!(incident.condition_incident_id),
          "output:" <> incident.stream_id,
          incident.id,
          severities,
          changes
        ]
      )

    wake(changed.rows)
  end

  def record!([], _), do: :ok

  # Call only for newly committed boundaries under the same assignment and
  # condition locks as capture. A refresh arriving after an overdue expiry
  # cannot erase the intervening unknown, even when both share one transaction.
  def record!(transitions, now) do
    changes =
      Enum.map(transitions, fn t ->
        %{
          stream: t.stream_id,
          generation: t.generation,
          id: t.id,
          unknown: if(is_nil(t.value), do: t.effective_at)
        }
      end)

    changed =
      Repo.cached_query!(
        """
        WITH changes AS (
          SELECT CASE WHEN i.condition_incident_id IS NULL THEN 'individual' ELSE 'condition' END AS kind,
                 coalesce(i.condition_incident_id,i.id) AS episode_id, i.id AS contribution, b.*
          FROM jsonb_to_recordset($1::jsonb) b(stream uuid, generation integer, id bigint, unknown timestamp)
          JOIN incidents i ON i.stream_id=b.stream AND i.status='open'
        ), by_stream AS (
          SELECT kind,episode_id,stream,
                 jsonb_agg(jsonb_build_object('contribution',contribution,'generation',generation,
                                              'id',id,'unknown',unknown)) AS entries
          FROM changes GROUP BY kind,episode_id,stream
        ), owners AS (
          -- Keep every boundary for a stream. A join against expanded pins can
          -- rescan all supporters per change when statistics are missing.
          SELECT kind,episode_id,jsonb_object_agg('output:'||stream::text,entries) AS changed
          FROM by_stream GROUP BY kind,episode_id
        -- Extract grants before expanding supporters. Inlining this step makes
        -- PostgreSQL repeatedly decompress the same event for each grant check.
        ), pinned_facts AS MATERIALIZED (
          SELECT r.kind,r.episode_id,r.scope,r.last_transition_id,owners.changed,
                 f->'supporters' AS supporters,w.evidence->'context_grants' AS grants
          FROM owners
          JOIN context_reassessments r USING(kind,episode_id)
          JOIN notification_decision_work w ON w.event_id=r.event_id
          CROSS JOIN LATERAL jsonb_array_elements(w.evidence->'facts') f
          WHERE (r.kind='individual' OR (f->>'id'=r.scope AND EXISTS (
            SELECT FROM condition_facts fact WHERE fact.condition_incident_id=r.episode_id
              AND fact.id::text=r.scope AND fact.ended_at IS NULL)))
        ), affected AS (
          SELECT p.kind,p.episode_id,p.scope,max(c.id) AS last_id,min(c.unknown) AS unknown_at
          FROM pinned_facts p
          CROSS JOIN LATERAL jsonb_array_elements(p.supporters) s
          CROSS JOIN LATERAL jsonb_to_recordset(p.changed->(s->>'id'))
            c(contribution text,generation integer,id bigint,unknown timestamp)
          WHERE s->>'context_fingerprint' IS NOT NULL AND p.grants ? (s->>'id')
            AND s->>'incident_id'=c.contribution AND (s->>'context_generation')::integer=c.generation
            AND c.id>coalesce(p.last_transition_id,0)
          GROUP BY p.kind,p.episode_id,p.scope
        ), updated AS (
        UPDATE context_reassessments r SET revision=r.revision+1, last_transition_id=a.last_id,
          unknown_at=coalesce(r.unknown_at,a.unknown_at), changed_at=$2
        FROM affected a WHERE r.kind=a.kind AND r.episode_id=a.episode_id AND r.scope=a.scope
        )
        -- The comparison cursor retains the first event. A later selection
        -- may have pinned different contributors to this same open fact.
        SELECT episode_id FROM owners WHERE EXISTS
          (SELECT FROM notification_choice_scopes WHERE kind=owners.kind AND episode=owners.episode_id AND retired_at IS NULL)
        """,
        [changes, DateTime.to_naive(now)]
      )

    wake(changed.rows, Enum.group_by(transitions, &{&1.stream_id, &1.key}))
  end

  defp wake(episodes, transitions \\ %{})
  defp wake([], _), do: :ok

  defp wake(episodes, transitions) do
    # The per-scope cursor decides which approved keys changed. An additional
    # owner wake is harmless and never constitutes another measurement.
    events =
      for [event, scope, watch] <-
            Repo.cached_query!(
              """
              SELECT coalesce(h.event_id,d.event_id)::text,s.id,s.consumed
              FROM notification_choice_scopes s
              JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
              LEFT JOIN notification_condition_heads h ON s.kind='condition' AND h.owner_id=s.episode
              WHERE s.kind IN ('individual','condition') AND s.episode=ANY($1::uuid[]) AND s.retired_at IS NULL AND (d.outcome IS NULL OR EXISTS
                (SELECT FROM notification_omissions o WHERE o.scope_id=s.id AND o.state='waiting'))
              ORDER BY s.id FOR UPDATE OF s
              """,
              [Enum.uniq(List.flatten(episodes))]
            ).rows,
          uniq: true do
        Mondek.NotificationChoiceRevision.mark!(scope, watch, transitions)
        Mondek.NotificationChoiceRevision.event(scope, event)
      end

    Enum.each(events, &Mondek.NotificationStagingWorker.enqueue!/1)

    :ok
  end
end
