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
      control: NotificationPublication.hash({owner, members, restrictions, gates}),
      evidence: %{contributions: contributions, rows: rows}
    }
  end

  def consume!(scope, cursor, revision) do
    [[prior]] =
      Repo.cached_query!("SELECT consumed FROM notification_choice_scopes WHERE id=$1", [scope]).rows

    current = revision.consumed
    # Field approval changes establish a new baseline. A disappearing
    # contribution, unlike a removed input, is a real support change.
    changed =
      Enum.any?(prior || %{}, fn {key, value} ->
        case Map.fetch(current, key) do
          {:ok, next} -> next != value
          :error -> match?([_, true], value)
        end
      end)

    if prior != current do
      Repo.cached_query!("UPDATE notification_choice_scopes SET consumed=$2 WHERE id=$1", [
        scope,
        current
      ])
    end

    if changed, do: cursor + 1, else: cursor
  end
end
