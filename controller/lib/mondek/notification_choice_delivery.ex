# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoiceDelivery do
  @moduledoc """
  Delivery authority for the internal choice fixture. The occurrence holds
  a reference only. The immutable decision, its send and its policy revision
  supply the action, disclosure ceiling and endpoint identity. A current
  claim attaches it to one qualified native fact.
  """
  alias Mondek.{NotificationDecision, NotificationPolicy, NotificationRoute, Repo}
  require Repo

  def sends(event) do
    Repo.cached_query!(
      """
      WITH eligible AS (
        SELECT scope_id,fact,bool_and(eligible_at IS NOT NULL) AS complete
        FROM notification_choice_claims WHERE event_id=$1
        GROUP BY scope_id,fact
      )
      SELECT e.fact,d.id,d.policy_revision,d.menu->'grants',d.menu->'owners',
        s.action,cs.critical,cs.impacts
      FROM eligible e JOIN notification_choice_scopes cs ON cs.id=e.scope_id
      JOIN notification_choice_sends s ON s.scope_id=e.scope_id
      JOIN notification_selections d ON d.id=s.selection_id
      LEFT JOIN notification_choice_claims a ON a.event_id=$1 AND a.scope_id=e.scope_id
        AND a.fact=e.fact AND a.recipient=s.recipient AND a.destination=s.destination
      LEFT JOIN notification_omissions t ON t.scope_id=s.scope_id AND t.destination=s.destination
      WHERE t.state IS DISTINCT FROM 'cancelled'
        AND (cs.retired_at IS NULL OR t.state='expired')
        AND (a.eligible_at IS NOT NULL OR (a.event_id IS NULL AND e.complete
          AND NOT EXISTS (SELECT FROM jsonb_array_elements(d.menu->'fallback') f WHERE f->>'destination'=s.destination)))
        AND (t.state IS DISTINCT FROM 'expired' OR cs.kind<>'individual' OR
          $1=(SELECT w.event_id FROM notification_decision_work w JOIN notification_events n ON n.id=w.event_id
              JOIN incidents i ON i.id=cs.episode
              WHERE w.kind='individual' AND w.owner_id=i.stream_id AND w.evidence->>'incident_id'=i.id::text
                AND w.evidence->>'revision'=(SELECT evidence->>'revision' FROM notification_decision_work WHERE event_id=$1)
              ORDER BY n.inserted_at DESC,n.id DESC LIMIT 1))
      ORDER BY e.fact,s.recipient,s.destination,d.id
      """,
      [Ecto.UUID.dump!(event)]
    ).rows
    |> Enum.map(fn [fact, id, revision, grants, owners, action, critical, impacts] ->
      %{
        fact: fact,
        id: id,
        revision: revision,
        grants: grants || [],
        owners: owners || [],
        action: action,
        critical: critical,
        impacts: impacts
      }
    end)
  end

  # A newer head can be visible before its staging job. Continue only
  # within the original ceiling. A transferred claim fences the old send
  # until its new decision is settled and linked to this obligation.
  def current(c, p) do
    fact = if c.kind == "individual", do: hd(c.evidence["facts"])["id"], else: p["fact"]

    rows =
      Repo.cached_query!(
        """
          SELECT d.id,d.policy_revision,d.menu->'grants',d.menu->'owners',s.action,
            cs.critical,cs.impacts,
            EXISTS(SELECT FROM notification_choice_claims a WHERE a.event_id=$2 AND a.fact=$3
              AND a.scope_id=cs.id AND a.eligible_at IS NOT NULL),
            EXISTS(SELECT FROM notification_choice_claims a WHERE a.event_id=$2 AND a.fact=$3
              AND a.scope_id<>cs.id AND EXISTS (SELECT FROM jsonb_array_elements(d.menu->'fallback') f
                WHERE f->>'destination'=a.destination)),
            EXISTS(SELECT FROM notification_choice_claims a JOIN notification_choice_scopes n ON n.id=a.scope_id
              JOIN notification_selections b ON b.scope_id=n.id AND b.revision=n.revision
              WHERE a.event_id=$2 AND a.fact=$3 AND (b.outcome IS NULL OR EXISTS(
                SELECT FROM notification_choice_sends next WHERE next.scope_id=a.scope_id
                  AND next.recipient=$4 AND next.destination=$5
                  AND next.action->>'urgency'=s.action->>'urgency'
                  AND (cs.kind='condition' OR $3=$6)))
              AND EXISTS (SELECT FROM jsonb_array_elements(d.menu->'fallback') f WHERE f->>'destination'=a.destination))
          FROM notification_choice_obligations o JOIN notification_choice_sends s
            USING(selection_id,recipient,destination)
          JOIN notification_selections d ON d.id=s.selection_id
          JOIN notification_choice_scopes cs ON cs.id=s.scope_id
          WHERE o.obligation_id=$1 AND o.recipient=$4 AND o.destination=$5
          ORDER BY d.id DESC
        """,
        [
          Ecto.UUID.dump!(c.row.obligation_id),
          Ecto.UUID.dump!(c.id),
          fact,
          p["recipient"],
          p["destination"],
          p["fact"]
        ]
      ).rows

    original = Enum.find(rows, &(hd(&1) == p["choice_id"]))
    active = Enum.find(rows, &Enum.at(&1, 7))

    cond do
      is_nil(original) ->
        :blocked

      active ->
        authorize(c, active, fact)

      List.last(original) ->
        :pending_choice

      Enum.at(original, 8) ->
        :ended

      true ->
        case authorize(c, original, fact) do
          :pending_choice ->
            # The head advanced outside the old ceiling. Once native staging
            # has finished without a matching claim it owns this escalation.
            case Repo.cached_query!(
                   "SELECT staging_job,policy_revision FROM notification_decision_work WHERE event_id=$1",
                   [Ecto.UUID.dump!(c.id)]
                 ).rows do
              [[nil, revision]] when c.kind == "condition" -> {:native, revision}
              [[nil, _]] -> :ended
              _ -> :pending_choice
            end

          result ->
            result
        end
    end
  end

  defp authorize(c, [id, revision, grants, owners, action, critical, impacts | _], fact) do
    send = %{
      fact: fact,
      id: id,
      revision: revision,
      grants: grants || [],
      owners: owners || [],
      action: action,
      critical: critical,
      impacts: impacts
    }

    case project(c, send) do
      {:ok, a} -> {:ok, a, send}
      other -> other
    end
  end

  # A late staging wake must not create another credit for an opening
  # which will itself refresh its evidence at admission.
  # Individual observation IDs change with attention. A pending action
  # follows the new observation on its existing obligation. A receipt for
  # an earlier observation still permits a legitimate later repeat.
  def prior_individual(send, event) do
    case Repo.cached_query!(
           """
             SELECT m.id FROM notification_choice_obligations o
             JOIN occurrences m ON m.obligation_id=o.obligation_id
             WHERE o.selection_id=$1 AND o.recipient=$2 AND o.destination=$3
               AND (m.projection->>'event'=$4 OR m.status IN ('pending','retrying','delivering','exhausted')
                 OR EXISTS(SELECT FROM notification_omissions t WHERE t.selection_id=o.selection_id
                   AND t.destination=o.destination AND t.state='expired' AND m.status='delivered'
                   AND m.attention_revision=(SELECT (evidence->>'revision')::integer FROM notification_decision_work WHERE event_id=$4::text::uuid)))
               AND NOT EXISTS(SELECT FROM occurrences n WHERE n.obligation_id=m.obligation_id
                 AND n.message_version>m.message_version)
             ORDER BY m.inserted_at DESC LIMIT 1
           """,
           [send.id, send.action["recipient"], send.action["destination"], event]
         ).rows do
      [[id]] -> Repo.get!(Mondek.Occurrence, Ecto.UUID.load!(id))
      [] -> nil
    end
  end

  def staged?(send) do
    Repo.cached_query!(
      """
        SELECT FROM notification_choice_obligations o JOIN occurrences m ON m.obligation_id=o.obligation_id
        WHERE o.selection_id=$1 AND o.recipient=$2 AND o.destination=$3
          AND m.projection->>'fact'=$4 LIMIT 1
      """,
      [send.id, send.action["recipient"], send.action["destination"], send.fact]
    ).num_rows > 0
  end

  def project(c, send) do
    a = send.action
    name = a["destination"]
    recipient = a["recipient"]
    {pinned, project} = NotificationPolicy.compiled!(send.revision)
    identity = pinned.endpoints[name]

    with true <-
           not is_nil(identity) and c.active != nil and c.active.endpoints[name] == recipient,
         true <- c.current.endpoints[name] == identity and c.endpoints[name] == identity,
         %{} = fact <- Enum.find(c.evidence["facts"], &(&1["id"] == send.fact)) do
      grant = Enum.find(send.grants, &(&1["recipient"] == recipient))

      allowed =
        for s <- fact["supporters"],
            is_nil(grant) or
              (send.revision == c.current.revision and
                 Enum.all?(
                   send.owners,
                   &(&1 in NotificationDecision.recipients(project, s["selector"]) and
                       &1 not in s["denied"])
                 )),
            authorized?(s, recipient, project, c.active, grant),
            do: s

      eligible = Enum.filter(allowed, & &1["eligible"])
      critical = Enum.any?(eligible, &((&1["severity"] || fact["severity"]) == "CRIT"))
      impacts = for s <- eligible, do: s["impact_key"] || fact["impact_key"]

      cond do
        c.kind == "individual" and fact["severity"] not in ~w(WARN CRIT) ->
          :ended

        allowed == [] ->
          :blocked

        eligible == [] ->
          :held

        critical and not send.critical ->
          :pending_choice

        Enum.any?(impacts, &(&1 && ("impact:" <> &1) not in send.impacts)) ->
          :pending_choice

        true ->
          action = %{
            "recipient" => recipient,
            "destinations" => [name],
            "fact_id" => send.fact,
            "status" => "direct",
            "preference" => %{"urgency" => a["urgency"]},
            "requested_urgency" => a["requested_urgency"],
            "severity" => if(critical, do: "CRIT", else: "WARN"),
            "protected" => a["protected"],
            "exact_case_eligible" => a["exact_case_eligible"],
            "batch" => a["batch"],
            "authorized_ids" => MapSet.new(allowed, & &1["id"]),
            "supporter_ids" => Enum.uniq(Enum.map(eligible, & &1["id"]))
          }

          {:ok, action}
      end
    else
      _ -> :blocked
    end
  end

  defp authorized?(s, r, pinned, current, nil) do
    r not in s["denied"] and r in NotificationDecision.recipients(pinned, s["selector"]) and
      r in NotificationDecision.recipients(current, s["selector"])
  end

  defp authorized?(s, r, pinned, current, grant) do
    selector = s["selector"]
    key = Mondek.NotificationProject.block_selector(%{selector: selector})

    r not in s["denied"] and key not in pinned.blocks and key not in current.blocks and
      NotificationRoute.matches?(selector, grant["match"])
  end

  # A recovery may merge several attempted messages. Validate each origin
  # under its own grant before combining any still-visible contributors.
  def disclosure(c, %{"choice_id" => id, "recipient" => recipient, "destination" => name}) do
    case Repo.cached_query!(
           """
             SELECT d.menu->'grants', d.policy_revision FROM notification_selections d
             JOIN notification_choice_sends s ON s.selection_id=d.id
             WHERE d.id=$1 AND s.recipient=$2 AND s.destination=$3
           """,
           [id, recipient, name]
         ).rows do
      [[grants, revision]] ->
        case Enum.find(grants || [], &(&1["recipient"] == recipient)) do
          nil -> c.active
          grant when revision == c.current.revision -> %{c.active | mappings: [grant]}
          _ -> nil
        end

      [] ->
        nil
    end
  end

  def disclosure(c, _), do: c.active

  # These pairs prove cycle continuity only. Never feed them back into
  # ordinary mappings, action selection or context disclosure.
  def continuing(_, nil, _, _), do: []
  def continuing(_, _, _, []), do: []

  def continuing(owner, revision, cycles, pairs) do
    pins =
      Repo.cached_query!(
        """
          SELECT DISTINCT n.recipient, member.id FROM notification_obligations n
          JOIN occurrences m ON m.obligation_id=n.id
          JOIN notification_choice_obligations o ON o.obligation_id=n.id
          JOIN notification_selections d ON d.id=o.selection_id
          CROSS JOIN LATERAL jsonb_array_elements_text(m.projection#>'{manifest,supporter_ids}') member(id)
          WHERE n.owner_kind='condition' AND n.owner_id=$1 AND n.purpose='failure'
            AND d.policy_revision=$2 AND m.projection->>'choice_id'=d.id::text
            AND m.projection->>'cycle'=($3::jsonb)->>n.recipient
            AND EXISTS(SELECT FROM jsonb_array_elements(d.menu->'grants') g
                       WHERE g->>'recipient'=n.recipient)
        """,
        [Ecto.UUID.dump!(owner), revision, cycles]
      ).rows
      |> MapSet.new(fn [recipient, id] -> {recipient, id} end)

    Enum.filter(pairs, &MapSet.member?(pins, &1))
  end

  def cycle(%{kind: "condition"} = c, action) do
    r = action["recipient"]
    cycle = c.evidence["cycles"][r] || c.id

    Repo.cached_query!(
      """
        UPDATE notification_condition_heads SET
          cycles=jsonb_set(cycles,ARRAY[$2::text],to_jsonb($3::text)),
          members=jsonb_set(members,ARRAY[$2::text],(
            SELECT jsonb_agg(DISTINCT value) FROM jsonb_array_elements(
              coalesce(members->$2::text,'[]') || $4::jsonb)))
        WHERE event_id=$1
      """,
      [Ecto.UUID.dump!(c.id), r, cycle, action["supporter_ids"]]
    )

    put_in(c, [:evidence, "cycles", r], cycle)
  end

  def cycle(c, _), do: c
end
