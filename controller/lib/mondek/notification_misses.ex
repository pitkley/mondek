# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationMisses do
  @moduledoc """
  A missing route without an obligation has no automatic catch-up. Track
  misses separately from held work, with an explicit release per endpoint.
  """
  require Mondek.Repo

  alias Mondek.{NotificationProject, Repo}

  def list(page) do
    for [event, fact, recipient, reason, immediate] <-
          Repo.query!(
            """
              SELECT event_id::text,fact,recipient,reason,immediate FROM notification_route_misses
              WHERE NOT closed ORDER BY immediate DESC,event_id,fact,recipient LIMIT 50 OFFSET $1
            """,
            [(page - 1) * 50]
          ).rows do
      %{event: event, fact: fact, recipient: recipient, reason: reason, immediate: immediate}
    end
  end

  def track(c, actions) do
    event = Ecto.UUID.dump!(c.id)
    ids = Enum.map(c.evidence["facts"], & &1["id"])
    by_fact = Enum.group_by(actions, & &1["fact_id"])

    blocked =
      for a <- actions, a["status"] == "blocked" do
        %{
          fact: a["fact_id"],
          recipient: a["recipient"],
          reason: a["reason"],
          immediate: a["preference"]["urgency"] == "immediate"
        }
      end

    missing =
      for f <- c.evidence["facts"],
          not Map.has_key?(by_fact, f["id"]),
          Enum.any?(f["supporters"], fn s ->
            s["eligible"] and
              MapSet.size(Mondek.NotificationDecision.recipients(c.project, s["selector"])) == 0 and
              NotificationProject.block_selector(%{id: s["id"], selector: s["selector"]}) not in c.project.blocks
          end) do
        %{fact: f["id"], recipient: "*", reason: "unmapped", immediate: false}
      end

    if missing ++ blocked != [] do
      Repo.cached_query!(
        """
        INSERT INTO notification_route_misses(event_id,fact,recipient,reason,immediate)
        SELECT $1,fact,recipient,reason,immediate FROM jsonb_to_recordset($2)
          AS b(fact text,recipient text,reason text,immediate boolean)
        ON CONFLICT DO NOTHING
        """,
        [event, missing ++ blocked]
      )
    end

    Repo.cached_query!(
      "SELECT fact,recipient FROM notification_route_misses WHERE event_id=$1 AND fact=ANY($2)",
      [event, ids]
    ).rows
    |> MapSet.new()
  end

  def close(c) do
    ids =
      if c.done or c.terminal,
        do: Enum.map(c.evidence["facts"], & &1["id"]),
        else: MapSet.to_list(c.restored)

    if ids != [] do
      Repo.cached_query!(
        "UPDATE notification_route_misses SET closed=true WHERE event_id=$1 AND fact=ANY($2) AND NOT closed",
        [Ecto.UUID.dump!(c.id), ids]
      )
    end
  end

  def pending?(event, fact, recipient, destination) do
    Repo.cached_query!(
      "SELECT FROM notification_route_misses WHERE event_id=$1 AND fact=$2 AND recipient IN ('*',$3) AND NOT closed
        AND NOT EXISTS (SELECT FROM notification_route_releases WHERE event_id=$1 AND fact=$2 AND recipient=$3 AND destination=$4 AND outcome IN ('reserved','covered'))",
      [Ecto.UUID.dump!(event), fact, recipient, destination]
    ).num_rows > 0
  end

  def record(c, item, actor, result, row, actions) do
    Repo.query!(
      """
        INSERT INTO notification_route_releases(id,event_id,fact,recipient,destination,revision,actor,outcome,occurrence_id)
        VALUES (gen_random_uuid(),$1,$2,$3,$4,$5,$6,$7,$8)
      """,
      [
        Ecto.UUID.dump!(c.id),
        item["fact"],
        item["recipient"],
        item["destination"],
        c.current.revision,
        actor,
        result,
        row && Ecto.UUID.dump!(row.id)
      ]
    )

    if result in ["reserved", "covered"] do
      targets =
        for a <- actions,
            a["fact_id"] == item["fact"],
            a["status"] == "direct",
            id <- a["destinations"],
            do: %{recipient: a["recipient"], destination: id}

      Repo.query!(
        """
        UPDATE notification_route_misses m SET closed=true
        WHERE event_id=$1 AND fact=$2 AND recipient IN ('*',$3)
        AND NOT EXISTS (
          SELECT FROM jsonb_to_recordset($4) AS t(recipient text,destination text)
          WHERE (m.recipient='*' OR m.recipient=t.recipient)
            AND NOT EXISTS (
              SELECT FROM notification_route_releases r
              WHERE r.event_id=m.event_id AND r.fact=m.fact AND r.recipient=t.recipient
                AND r.destination=t.destination AND r.outcome IN ('reserved','covered')))
        """,
        [Ecto.UUID.dump!(c.id), item["fact"], item["recipient"], targets]
      )
    end

    %{status: result, id: row && row.id}
  end
end
