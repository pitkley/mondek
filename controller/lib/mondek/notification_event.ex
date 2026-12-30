# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEvent do
  @moduledoc """
  Frozen intent for one native transition under its owner's transaction.
  A fact can appear on successive messages and a message may settle several
  facts or deferred events. No transport settings or rendered bodies are copied.
  """
  alias Mondek.{NotificationOwnership, Repo}

  def record!(kind, owner, replay, at, outcomes, transition \\ nil) do
    material =
      Enum.any?(outcomes, fn {_, decision, _, _, _} ->
        decision in [:created, :deferred, :suppressed]
      end)

    if !material and kind == "monitoring", do: coalesce!(outcomes)

    if outcomes != [] or kind == "condition" do
      id = Ecto.UUID.bingenerate()
      key = [kind, Ecto.UUID.dump!(owner), replay]

      # A covered support change may alter a proposed route even though
      # the installation already has a message. Never create another one.
      case Repo.query!(
             """
             WITH policy AS MATERIALIZED (
               SELECT p.revision FROM notification_policy_pointer p
               JOIN notification_policy_snapshots s USING(revision)
               WHERE s.manifest IS NOT NULL
             ), inserted AS (
               INSERT INTO notification_events(kind,owner_id,replay_key,id,inserted_at,generation)
               SELECT $1,$2,$3,$4,$5,generation FROM notification_activation
               WHERE $6 OR EXISTS (SELECT FROM policy)
               ON CONFLICT (kind,owner_id,replay_key) DO NOTHING RETURNING id
             )
             SELECT id,(SELECT revision FROM policy) FROM inserted
             """,
             key ++ [id, at, material]
           ).rows do
        [[^id, revision]] ->
          store!(id, outcomes)

          if revision,
            do:
              Mondek.NotificationEvidence.capture!(
                id,
                kind,
                owner,
                revision,
                outcomes,
                transition
              )

          Ecto.UUID.load!(id)

        [] when material ->
          [[existing]] =
            Repo.query!(
              "SELECT id FROM notification_events WHERE kind=$1 AND owner_id=$2 AND replay_key=$3",
              key
            ).rows

          Ecto.UUID.load!(existing)

        [] ->
          nil
      end
    end
  end

  defp row({target, decision, reason, native, message}) do
    %{
      endpoint: NotificationOwnership.key(target),
      name:
        get_in(target.payload, ["webhook_delivery", "destination_id"]) ||
          get_in(target.payload, ["email", "destination_id"]),
      native: native,
      outcome: to_string(decision),
      reason: reason,
      message: if(is_map(message), do: message.id, else: message)
    }
  end

  defp store!(_, []), do: :ok

  defp store!(id, outcomes) do
    rows = Enum.map(outcomes, &row/1) |> Enum.uniq()
    expected = Enum.count(rows, & &1.message)

    %{num_rows: ^expected} =
      Repo.query!(
        """
        WITH input AS (
          SELECT * FROM jsonb_to_recordset($2) AS x(endpoint text,name text,native text,outcome text,reason text,message uuid)
        ), facts AS (
          INSERT INTO notification_event_facts(event_id,destination_identity,destination_id,native_id,outcome,reason)
          SELECT $1,endpoint,name,native,outcome,reason FROM input
          RETURNING *
        )
        INSERT INTO notification_event_messages(fact_id,occurrence_id)
        SELECT f.id,o.id FROM facts f JOIN input i ON
          (f.destination_identity,f.native_id,f.reason)=(i.endpoint,i.native,i.reason)
        JOIN occurrences o ON o.id=i.message AND mondek_recipient(o.destination,o.payload)=i.endpoint
        """,
        [id, rows]
      )
  end

  # Coalescing doesn't trigger a fresh event. Preserve added interruptions
  # on the opening decision so a future selected split can still trace them.
  defp coalesce!(outcomes) do
    rows = for {_, :covered, "coalesced", _, _} = o <- outcomes, do: row(o)

    if rows != [] do
      Repo.query!(
        """
        WITH input AS (
          SELECT * FROM jsonb_to_recordset($1) AS x(endpoint text,name text,native text,outcome text,reason text,message uuid)
        ), facts AS (
          INSERT INTO notification_event_facts(event_id,destination_identity,destination_id,native_id,outcome,reason)
          SELECT f.event_id,i.endpoint,i.name,i.native,i.outcome,'coalesced_member'
          FROM input i JOIN (
            SELECT occurrence_id,min(fact_id) AS fact_id FROM notification_event_messages
            WHERE occurrence_id IN (SELECT message FROM input) GROUP BY occurrence_id
          ) opening ON opening.occurrence_id=i.message
          JOIN notification_event_facts f ON opening.fact_id=f.id AND f.destination_identity=i.endpoint
          ON CONFLICT DO NOTHING RETURNING *
        )
        INSERT INTO notification_event_messages(fact_id,occurrence_id)
        SELECT f.id,i.message FROM facts f JOIN input i ON
          (f.destination_identity,f.native_id)=(i.endpoint,i.native)
        """,
        [rows]
      )
    end
  end

  def link!(event_id, occurrence) do
    Repo.query!(
      """
      INSERT INTO notification_event_messages(fact_id,occurrence_id)
      SELECT id,$2 FROM notification_event_facts
      WHERE event_id=$1 AND destination_identity=$3 AND outcome='deferred'
      ON CONFLICT DO NOTHING
      """,
      [
        Ecto.UUID.dump!(event_id),
        Ecto.UUID.dump!(occurrence.id),
        NotificationOwnership.key(occurrence)
      ]
    )
  end

  def split!(previous, successor, ids) do
    Repo.query!(
      """
      INSERT INTO notification_event_messages(fact_id,occurrence_id)
      SELECT m.fact_id,$2 FROM notification_event_messages m
      JOIN notification_event_facts f ON f.id=m.fact_id
      WHERE m.occurrence_id=$1 AND ($3::text[] IS NULL OR f.native_id=ANY($3))
        AND f.destination_identity=$4
      ON CONFLICT DO NOTHING
      """,
      [
        Ecto.UUID.dump!(previous.id),
        Ecto.UUID.dump!(successor.id),
        ids,
        NotificationOwnership.key(successor)
      ]
    )
  end

  # A deferred decision remains historical evidence even if it is replaced,
  # retired or settles without owing a message. The stream is authoritative
  # for whether an unrendered boundary is still waiting for qualification.
  def details(id) do
    result =
      Repo.query!(
        """
        SELECT f.destination_identity,f.destination_id,f.native_id,
               f.outcome AS original_outcome,
               CASE WHEN f.outcome='deferred' AND m.fact_id IS NULL AND s.id IS NULL
                    THEN 'skipped' ELSE f.outcome END AS outcome,
               CASE WHEN f.outcome='deferred' AND m.fact_id IS NULL AND s.id IS NULL
                    THEN 'boundary_ended' ELSE f.reason END AS reason,
               o.id::text AS occurrence_id,o.obligation_id::text,o.message_version,o.status
        FROM notification_event_facts f
        JOIN notification_events e ON e.id=f.event_id
        LEFT JOIN result_streams s ON s.id=e.owner_id AND s.retired_at IS NULL
          AND s.flap_delivery->>'deferred_event_id'=e.id::text
        LEFT JOIN notification_event_messages m ON m.fact_id=f.id
        LEFT JOIN occurrences o ON o.id=m.occurrence_id
        WHERE f.event_id=$1 ORDER BY f.id,o.message_version,o.id
        """,
        [Ecto.UUID.dump!(id)]
      )

    Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))
  end

  def prune!(cutoff, limit) do
    Repo.query!(
      """
      DELETE FROM notification_events WHERE id IN (
        SELECT e.id FROM notification_events e
        WHERE e.inserted_at < $1
          AND NOT EXISTS (SELECT FROM occurrences o WHERE o.projection IS NOT NULL AND o.projection->>'event'=e.id::text)
          AND NOT EXISTS (SELECT FROM notification_condition_heads h JOIN condition_incidents i ON i.id=h.owner_id
            WHERE h.event_id=e.id AND i.status='open')
          AND NOT EXISTS (SELECT FROM notification_choice_scopes s WHERE s.anchor=e.id)
          AND NOT EXISTS (SELECT FROM notification_selections d WHERE d.event_id=e.id)
          AND NOT EXISTS (SELECT FROM notification_choice_claims c
            JOIN notification_choice_scopes s ON s.id=c.scope_id
            JOIN notification_decision_work w ON w.event_id=c.event_id
            WHERE c.event_id=e.id AND (
              w.staging_job IS NOT NULL OR
              (s.kind='individual' AND EXISTS (SELECT FROM incidents i WHERE i.id=s.episode
                AND i.status='open' AND i.attention_revision::text=w.evidence->>'revision'))
              OR (s.kind='condition' AND EXISTS (SELECT FROM condition_incidents i
                WHERE i.id=s.episode AND i.status='open'))))
          AND NOT EXISTS (SELECT FROM context_reassessments r WHERE r.event_id=e.id AND
            ((r.kind='individual' AND EXISTS (SELECT FROM incidents i WHERE i.id=r.episode_id AND i.status='open'))
            OR (r.kind='condition' AND EXISTS (SELECT FROM condition_facts f
              WHERE f.condition_incident_id=r.episode_id AND f.id::text=r.scope AND f.ended_at IS NULL))))
          AND NOT EXISTS (SELECT FROM notification_decision_work w WHERE w.event_id=e.id AND w.due_at IS NOT NULL)
          AND NOT EXISTS (SELECT FROM notification_event_facts f
            JOIN notification_event_messages m ON m.fact_id=f.id WHERE f.event_id=e.id)
          AND NOT EXISTS (SELECT FROM result_streams s WHERE s.id=e.owner_id AND s.retired_at IS NULL
            AND s.flap_delivery->>'deferred_event_id'=e.id::text)
        ORDER BY e.inserted_at,e.id LIMIT $2
      )
      """,
      [cutoff, limit]
    ).num_rows
  end
end
