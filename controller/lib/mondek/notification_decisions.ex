# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDecisions do
  @moduledoc "Operator summaries and reviewed rescue for delegated notification actions."
  alias Mondek.{NotificationChoiceDelivery, NotificationOmission, NotificationQualification, Repo}
  require Repo

  @salt "notification-rescue-v1"
  @filters ~w(all skipped pending exhausted blocked delivered)
  def filters, do: @filters

  def list(filter, page) when filter in @filters and page in 1..10000 do
    result =
      Repo.cached_query!(
        """
        WITH actions AS (
          SELECT s.id AS scope,s.kind,s.episode::text,s.first_eligible,
            CASE WHEN s.critical THEN 'CRIT' ELSE 'WARN' END AS initial_health,
            d.id AS generation,authority.id AS authority_id,authority.outcome,authority.result,d.deadline,d.outcome IS NULL AS deciding,
            a.recipient,a.destination,a.urgency,a.requested_urgency,
            o.id AS omission,o.due_at,o.rescued_at,r.actor,
            m.id::text AS notification,m.status AS delivery,
            CASE WHEN m.status='exhausted' THEN 'exhausted'
                 WHEN m.status='delivered' THEN 'delivered'
                 WHEN m.transport_expires_at IS NOT NULL AND m.status IN ('pending','retrying','delivering','expired') THEN 'blocked'
                 WHEN m.status IN ('suppressed','expired','superseded') THEN 'closed'
                 WHEN m.id IS NULL AND a.selected AND EXISTS (
                   SELECT FROM notification_projection_issues p JOIN notification_choice_claims claim USING(event_id,fact)
                   WHERE claim.scope_id=s.id AND claim.destination=a.destination AND claim.recipient=a.recipient
                     AND claim.event_id=(SELECT latest.event_id FROM notification_choice_claims latest
                       JOIN notification_events ev ON ev.id=latest.event_id WHERE latest.scope_id=s.id
                       AND latest.recipient=a.recipient AND latest.destination=a.destination
                       ORDER BY ev.inserted_at DESC,ev.id DESC LIMIT 1)
                     AND p.destination=a.destination AND p.recipient=a.recipient
                 ) THEN 'blocked'
                 WHEN o.state='waiting' THEN 'skipped'
                 WHEN o.state='cancelled' OR d.outcome='superseded' THEN 'closed'
                 WHEN a.selected AND m.id IS NULL AND d.outcome IS NOT NULL THEN 'unconfirmed'
                 ELSE 'pending' END AS status
          FROM notification_choice_scopes s
          JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
          JOIN notification_selections first ON first.scope_id=s.id AND first.revision=0
          CROSS JOIN LATERAL (
            SELECT f->>'recipient' AS recipient,f->>'destination' AS destination,f->>'urgency' AS urgency,
              f->>'requested_urgency' AS requested_urgency,false AS selected,NULL::bigint AS authority
            FROM jsonb_array_elements(first.menu->'fallback') f
            WHERE NOT EXISTS (SELECT FROM notification_choice_sends x WHERE x.scope_id=s.id AND x.destination=f->>'destination')
            UNION ALL
            SELECT x.recipient,x.destination,x.action->>'urgency',x.action->>'requested_urgency',true,x.selection_id
            FROM notification_choice_sends x WHERE x.scope_id=s.id
          ) a
          LEFT JOIN notification_omissions o ON o.scope_id=s.id AND o.destination=a.destination
          JOIN notification_selections authority ON authority.id=coalesce(a.authority,o.selection_id,d.id)
          LEFT JOIN notification_rescues r ON r.omission_id=o.id
          LEFT JOIN LATERAL (
            SELECT DISTINCT ON (link.obligation_id) occurrence.id,occurrence.status,occurrence.transport_expires_at FROM notification_choice_obligations link
            JOIN occurrences occurrence ON occurrence.obligation_id=link.obligation_id
            WHERE link.selection_id=a.authority AND link.destination=a.destination
            ORDER BY link.obligation_id,occurrence.message_version DESC
          ) m ON true
        )
        SELECT * FROM actions WHERE $1='all' OR status=$1 OR ($1='pending' AND status='unconfirmed')
        ORDER BY scope DESC,destination,notification LIMIT 21 OFFSET $2
        """,
        [filter, (page - 1) * 20]
      )

    %{
      items: for(row <- Enum.take(result.rows, 20), do: Map.new(Enum.zip(result.columns, row))),
      more: result.num_rows > 20,
      diagnostics: NotificationOmission.diagnostics()
    }
  end

  def review(id, actor), do: change(id, actor, :review)
  def apply_review(id, token, actor) when is_binary(token), do: change(id, actor, {:apply, token})

  defp change(id, actor, mode)
       when is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807 do
    case Repo.cached_query!(
           """
           SELECT a.event_id::text FROM notification_omissions o
           JOIN notification_choice_claims a USING(scope_id,recipient,destination)
           JOIN notification_events e ON e.id=a.event_id
           WHERE o.id=$1 AND o.state='waiting' AND a.eligible_at IS NOT NULL
           ORDER BY e.inserted_at DESC,e.id DESC LIMIT 1
           """,
           [id]
         ).rows do
      [[event]] -> NotificationQualification.with_choice(event, &locked(&1, id, actor, mode))
      [] -> {:error, :stale}
    end
  end

  defp change(_, _, _), do: {:error, :stale}

  defp locked(c, id, actor, mode) do
    unless c.live and not c.terminal and not c.done, do: Repo.rollback(:ineligible)

    rows =
      Repo.cached_query!(
        """
        SELECT d.id,s.episode,o.recipient,o.destination,o.due_at,o.action,
          original.policy_revision,s.critical,s.impacts,a.fact,d.outcome,d.deadline
        FROM notification_omissions o JOIN notification_choice_scopes s ON s.id=o.scope_id
        JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
        JOIN notification_selections original ON original.id=o.selection_id
        JOIN notification_choice_claims a ON a.scope_id=s.id AND a.recipient=o.recipient AND a.destination=o.destination
        WHERE o.id=$1 AND o.state='waiting' AND a.event_id=$2 AND a.eligible_at IS NOT NULL
          AND (s.kind='individual' OR EXISTS(SELECT FROM notification_condition_heads h WHERE h.owner_id=s.episode AND h.event_id=$2))
        ORDER BY a.fact FOR UPDATE OF s,d,o
        """,
        [id, Ecto.UUID.dump!(c.id)]
      ).rows

    if rows == [], do: Repo.rollback(:stale)
    [generation, episode, recipient, destination, due, action | _] = hd(rows)

    checks =
      for [_, _, _, _, _, _, revision, critical, impacts, fact, _, _] <- rows do
        NotificationChoiceDelivery.project(c, %{
          revision: revision,
          critical: critical,
          impacts: impacts,
          fact: fact,
          action: action,
          owners: [recipient],
          grants: []
        })
      end

    maximum = Enum.count(checks, &match?({:ok, _}, &1))

    if maximum == 0,
      do: Repo.rollback(if(:held in checks, do: :held, else: :blocked))

    stamp =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(
          {actor, c.id, id, rows, c.current.revision, c.gates,
           NotificationQualification.review_revisions(c), checks},
          [:deterministic]
        )
      )

    case mode do
      :review ->
        %{
          recipient: recipient,
          destination: destination,
          urgency: action["urgency"],
          due_at: due,
          maximum: maximum,
          episode: Ecto.UUID.load!(episode),
          review_token: Phoenix.Token.sign(MondekWeb.Endpoint, @salt, stamp)
        }

      {:apply, token} ->
        unless Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 300) ==
                 {:ok, stamp},
               do: Repo.rollback(:stale)

        case NotificationOmission.reserve_locked!(c, id, generation) do
          :stale ->
            Repo.rollback(:stale)

          :due ->
            %{status: "due", reserved: 0}

          [_ | _] = rows ->
            if length(rows) > maximum, do: Repo.rollback(:stale)

            Repo.cached_query!(
              "INSERT INTO notification_rescues(omission_id,selection_id,event_id,episode,actor,recipient,destination) VALUES ($1,$2,$3,$4,$5,$6,$7)",
              [id, generation, Ecto.UUID.dump!(c.id), episode, actor, recipient, destination]
            )

            %{status: "reserved", reserved: length(rows)}
        end
    end
  end
end
