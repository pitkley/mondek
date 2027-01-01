# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoiceRevision do
  @moduledoc "Scope-local evidence cursors and control fences for reviewed decisions."
  alias Mondek.{
    ContextEvaluation,
    ContextEvidence,
    NotificationPublication,
    NotificationProvider,
    NotificationRestrictions,
    Repo
  }

  require Repo

  # Equivalent observations inherit the selection. Its audit anchor stays fixed.
  def event(scope, anchor) do
    case Repo.cached_query!(
           """
           SELECT n.id::text FROM notification_choice_claims a
           JOIN notification_events n ON n.id=a.event_id
           JOIN notification_choice_scopes s ON s.id=a.scope_id
           JOIN incidents i ON i.id=s.episode
           JOIN notification_decision_work w ON w.event_id=n.id
           WHERE s.id=$1 AND s.kind='individual' AND a.eligible_at IS NOT NULL
             AND w.evidence->>'revision'=i.attention_revision::text
           ORDER BY n.inserted_at DESC,n.id DESC LIMIT 1
           """,
           [scope]
         ).rows do
      [[id]] -> id
      [] -> anchor
    end
  end

  def capture(c, menu, config) do
    review = NotificationProvider.review(menu, config.profile)
    pins = Enum.flat_map(menu.support, fn {_, _, pins} -> pins end)
    ids = Enum.map(pins, & &1["incident_id"]) |> Enum.uniq()
    contributions = ContextEvaluation.contributions(pins)

    fields =
      for {code, field} <- config.profile.context,
          code in config.inputs,
          Enum.all?(review.audiences, &(code in Map.fetch!(config.audiences, &1))),
          do: field

    keys =
      for p <- pins,
          field <- fields,
          %{key: key} <- [field.mappings[p["context_fingerprint"]]],
          %{stream_id: stream} <- [contributions[p["incident_id"]]],
          uniq: true,
          do: {stream, key}

    rows =
      Enum.map(keys, &elem(&1, 0))
      |> Enum.uniq()
      |> ContextEvidence.current(c.at)
      |> Map.new(&{{&1.stream_id, &1.key}, &1})
      |> Map.take(keys)

    revisions =
      for {stream, key} <- keys, into: %{} do
        row = Map.get(rows, {stream, key}, %{material_revision: 0, expires_at: nil})
        # Logical expiry precedes scanner persistence. Count it once.
        expired = if row.expires_at && not DateTime.after?(row.expires_at, c.at), do: 1, else: 0
        {stream <> "/" <> key, row.material_revision + expired}
      end

    # Freeze only the approved local release rules. No provider file or
    # credentials are needed to honor an omission after withdrawal.
    watches =
      for p <- pins,
          field <- fields,
          mapping = field.mappings[p["context_fingerprint"]],
          i = contributions[p["incident_id"]],
          uniq: true do
        %{
          incident: p["incident_id"],
          stream: i.stream_id,
          generation: i.generation,
          schema: p["context_fingerprint"],
          key: mapping.key,
          revision: Map.fetch!(revisions, i.stream_id <> "/" <> mapping.key),
          required: field.required,
          values: mapping.values,
          release_on: field.release_on
        }
      end

    support_sets =
      for {fact, level, ps} <- menu.support do
        %{
          fact: fact,
          impact: level["impact_key"],
          ids: Enum.uniq(Enum.map(ps, & &1["incident_id"]))
        }
      end

    support =
      for {fact, level, ps} <- menu.support,
          p <- ps,
          i = contributions[p["incident_id"]],
          into: %{} do
        current =
          i.status == "open" and not i.retired and
            (c.kind == "individual" or ContextEvaluation.supports?(level, i))

        key = if c.kind == "individual", do: "individual", else: fact
        {key <> "/" <> p["incident_id"], [i.generation, current]}
      end

    members =
      Repo.cached_query!(
        "SELECT id,attention_revision,acknowledgement_revision FROM incidents WHERE id=ANY($1::uuid[]) ORDER BY id",
        [Enum.map(ids, &Ecto.UUID.dump!/1)]
      ).rows

    owner =
      if c.kind == "condition",
        do: Map.take(c.native, [:attention_revision, :acknowledgement_revision])

    ids_by_output = MapSet.new(pins, & &1["id"])

    scopes =
      for f <- c.evidence["facts"],
          p <- f["supporters"],
          p["id"] in ids_by_output,
          uniq: true,
          do: NotificationRestrictions.scope_key(p["id"], p["selector"])

    restrictions =
      Repo.cached_query!(
        "SELECT request_id,status FROM notification_restrictions WHERE recipient=ANY($1) AND scope=ANY($2) ORDER BY request_id",
        [review.audiences, ["*" | scopes]]
      ).rows

    gates =
      Enum.filter(c.gates, &(&1[:fact] in menu.fact_ids and &1[:supporter] in ids_by_output))
      |> Enum.sort()

    %{
      consumed: Map.merge(support, revisions),
      watch: %{pins: ids, support: support_sets, fields: watches},
      control: NotificationPublication.hash({owner, members, restrictions, gates}),
      evidence: %{contributions: contributions, rows: rows}
    }
  end

  # A refresh can overtake staging. Remember a crossed boundary in the
  # measurement transaction, independently of the bounded transition log.
  def mark!(scope, %{"fields" => fields} = watch, transitions) do
    prior = Map.get(watch, "triggered", [])

    {fields, triggered} =
      Enum.map_reduce(fields, prior, fn field, hits ->
        transitions
        |> Map.get({field["stream"], field["key"]}, [])
        |> Enum.sort_by(&{&1.generation, &1.material_revision})
        |> Enum.reduce({field, hits}, fn t, {f, hits} ->
          # Optional evidence can resume after reconfiguration only with
          # the same approved mapping. Revision numbers restart at cutover.
          f =
            if not f["required"] and t.generation > f["generation"] and
                 t.schema_fingerprint == f["schema"] and not is_nil(f["schema"]),
               do: %{f | "generation" => t.generation, "revision" => 0},
               else: f

          if t.generation == f["generation"] and t.material_revision > f["revision"] do
            before = f["values"][t.previous_value] || f["last_known"]
            value = f["values"][t.value]
            hit = (f["required"] and is_nil(value)) or [before, value] in f["release_on"]
            # Expiry alone is harmless for optional input. Preserve the last
            # known code across the gap for a reviewed worsening on refresh.
            f =
              if is_nil(value) and before,
                do: Map.put(f, "last_known", before),
                else: Map.delete(f, "last_known")

            {%{f | "revision" => t.material_revision},
             if(hit, do: [f["incident"] | hits], else: hits)}
          else
            {f, hits}
          end
        end)
      end)

    if fields != watch["fields"] or Enum.any?(triggered, &(&1 not in prior)) do
      Repo.cached_query!(
        "UPDATE notification_choice_scopes SET consumed=$2 WHERE id=$1",
        [scope, Map.merge(watch, %{"fields" => fields, "triggered" => Enum.uniq(triggered)})]
      )
    end
  end

  def mark!(_, _, _), do: :ok

  # Under the native lock, drop measured recoveries before checking triggers.
  # A later join cannot replace the last original failing supporter.
  def release_due!(kind, episode) do
    watches =
      Repo.cached_query!(
        """
        SELECT s.id,s.consumed FROM notification_choice_scopes s
        JOIN notification_omissions o ON o.scope_id=s.id
        WHERE s.kind=$1 AND s.episode=$2 AND s.retired_at IS NULL
          AND o.state='waiting' AND s.consumed ? 'pins'
        ORDER BY s.id FOR UPDATE OF s
        """,
        [kind, Ecto.UUID.dump!(episode)]
      ).rows

    if watches != [] do
      pins = for [_, w] <- watches, id <- w["pins"], uniq: true, do: %{"incident_id" => id}
      contributions = ContextEvaluation.contributions(pins)

      # A queued wake can refer to the previous condition head.
      facts =
        if kind == "condition" do
          Repo.cached_query!(
            "SELECT id::text FROM condition_facts WHERE condition_incident_id=$1 AND ended_at IS NULL",
            [Ecto.UUID.dump!(episode)]
          ).rows
          |> List.flatten()
        end

      for [id, w] <- watches do
        groups =
          for group <- w["support"],
              kind == "individual" or is_nil(group["impact"]) or group["fact"] in facts do
            {group["impact"],
             Enum.filter(group["ids"], fn pin ->
               i = contributions[pin]

               case i do
                 %{status: "closed"} ->
                   false

                 %{retired: true} ->
                   false

                 %{status: "open"} when kind == "condition" ->
                   is_nil(group["impact"]) or
                     ContextEvaluation.supports?(%{"impact_key" => group["impact"]}, i)

                 _ ->
                   true
               end
             end)}
          end

        # Equal-effect severity facts share a single original supporter set.
        groups =
          Enum.group_by(groups, &elem(&1, 0), &elem(&1, 1))
          |> Map.values()
          |> Enum.map(&List.flatten/1)

        remaining = List.flatten(groups)

        lost =
          Enum.any?(w["fields"], fn f ->
            i = contributions[f["incident"]]

            f["required"] and
              not match?(%{status: "closed", closure_reason: "measured_recovery"}, i) and
              (is_nil(i) or i.retired or i.status == "closed" or
                 (f["incident"] in remaining and i.generation != f["generation"]))
          end)

        if [] in groups or lost or Enum.any?(remaining, &(&1 in (w["triggered"] || []))),
          do: Mondek.NotificationOmission.release!(id)
      end
    end
  end
end
