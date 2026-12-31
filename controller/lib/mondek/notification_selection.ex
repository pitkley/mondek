# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationSelection do
  @moduledoc """
  Internal reservation ledger. The caller holds the native owner lock and
  supplies an eligible partition and monotone material cursor. Event identity
  links replays, while the episode and reviewed grant govern inheritance.
  """
  alias Mondek.{Repo, NotificationScheduler, NotificationOmission}
  require Repo

  # A worker replay without the original menu must honor the durable claim.
  def claims(event) do
    Repo.cached_query!(
      """
      SELECT c.fact,c.recipient,c.destination,s.selection_id
      FROM notification_choice_claims c LEFT JOIN notification_choice_sends s
        USING (scope_id,recipient,destination)
      WHERE c.event_id=$1
      """,
      [Ecto.UUID.dump!(event)]
    ).rows
    |> Map.new(fn [f, r, d, id] -> {{f, r, d}, id || :blocked} end)
  end

  # Selection authorizes an action. Native facts, cycles and repeat controls
  # still own delivery identity, including later updates on a flapping incident.
  def stage!(selection, p, reserve) do
    with %{projection: %{"choice_id" => _}} = row <- reserve.() do
      Repo.cached_query!(
        """
        INSERT INTO notification_choice_obligations(selection_id,recipient,destination,obligation_id)
        VALUES ($1,$2,$3,$4) ON CONFLICT DO NOTHING
        """,
        [
          selection,
          p["recipient"],
          p["destination"],
          Ecto.UUID.dump!(row.obligation_id || row.id)
        ]
      )

      row
    else
      _ -> nil
    end
  end

  def reserve!(set, menu, partition, material, controls, eligible, wait_ms, complete \\ true)
      when material >= 0 and wait_ms in 1..2000 do
    # Serialize creation with withdrawal of the fixture's single source.
    true = Repo.in_transaction?()
    Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774032)", [])
    {params, anchor, claims} = coverage(set, menu, partition)

    scope = lookup(params, claims, complete)
    # A changed group can overlap only part of an existing omission.
    # Never move those actions to a new decision. Unclaimed destinations
    # keep their ordinary routes if no complete reviewed menu remains.
    protected = NotificationOmission.protected?(claims, scope && hd(scope), params)

    scope =
      unless protected, do: scope || (complete && create!(params, anchor, eligible, material))

    if scope do
      [id, _, _, _] = scope
      keys = Map.get(set, :eligible_keys, MapSet.new())

      claims =
        for r <- claims do
          at = if {r.fact, r.recipient, r.destination} in keys, do: eligible
          Map.put(r, :eligible_at, at)
        end

      claim!(id, claims)

      if complete do
        material =
          if snapshot = set[:snapshot],
            do: Mondek.NotificationChoiceRevision.consume!(id, Enum.at(scope, 2), snapshot),
            else: material

        evaluate!(scope, set, menu, anchor, material, controls, eligible, wait_ms)
      end
    end
  end

  @doc false
  def inherit!(set, menu, partition, expected) do
    {params, _, claims} = coverage(set, menu, partition)

    if match?([^expected, _, _, _], lookup(params, claims, false)) do
      Repo.cached_query!(
        """
        INSERT INTO notification_choice_claims(event_id,fact,recipient,destination,scope_id,eligible_at)
        SELECT event_id,fact,recipient,destination,$1,
          (SELECT first_eligible FROM notification_choice_scopes WHERE id=$1)
        FROM jsonb_to_recordset($2)
          r(event_id uuid,fact text,recipient text,destination text)
        ON CONFLICT DO NOTHING
        """,
        [expected, claims]
      )
    end
  end

  defp coverage(set, menu, partition) do
    true = Repo.in_transaction?()
    {_policy, kind, episode, events} = set.identity
    levels = for fact <- menu.fact_ids, do: Map.fetch!(set.levels, fact)

    variants =
      for {fact, _, pins} <- Map.get(menu, :support, []), pin <- pins, pin["eligible"] == true do
        base = Map.fetch!(set.levels, fact)

        %{
          "severity" => pin["severity"] || base["severity"],
          "impact_key" => pin["impact_key"] || base["impact_key"]
        }
      end

    levels = levels ++ variants
    critical = Enum.any?(levels, &(&1["severity"] == "CRIT"))
    # A severity fact is distinct from an impact-only fact, even at the same level.
    impacts =
      levels
      |> Enum.map(fn l -> if key = l["impact_key"], do: "impact:" <> key, else: "severity" end)
      |> Enum.uniq()
      |> Enum.sort()

    # An impact can recur under the same label. Keep native lifetimes
    # separate from the routing partition so a shrinking set still matches.
    impact_facts =
      for {fact, level, _} <- Map.get(menu, :support, []),
          kind == :condition,
          level["impact_key"],
          do: fact

    params = [
      to_string(kind),
      Ecto.UUID.dump!(episode),
      partition,
      critical,
      impacts,
      Enum.sort(impact_facts)
    ]

    anchor = Ecto.UUID.dump!(hd(events))

    claims =
      for event <- events,
          fact <- menu.fact_ids,
          a <- menu.fallback,
          do: %{event_id: event, fact: fact, recipient: a.recipient, destination: a.destination}

    {params, anchor, claims}
  end

  defp evaluate!(
         [id, revision, cursor, ceiling] = scope,
         set,
         menu,
         anchor,
         material,
         controls,
         eligible,
         wait_ms
       ) do
    ceiling =
      case NotificationOmission.promote!(id) do
        :expired -> NotificationOmission.ceiling(id)
        :stale -> ceiling
      end

    policy = elem(set.identity, 0)
    support = for {fact, _, pins} <- Map.get(menu, :support, []), do: %{fact: fact, pins: pins}

    frozen =
      menu
      |> Map.put(:snapshot, set[:snapshot])
      |> Map.delete(:key)
      |> Map.put(:support, support)
      |> Map.put(:levels, Map.take(set.levels, menu.fact_ids))

    case Repo.cached_query!(
           """
           SELECT id,outcome,deadline,CASE WHEN EXISTS
             (SELECT FROM notification_provider_publications p WHERE p.id=d.provider_revision AND p.withdrawn_at IS NOT NULL)
             THEN 'removed' ELSE result END
           FROM notification_selections d WHERE scope_id=$1 AND revision=$2
           """,
           [id, revision]
         ).rows do
      [] ->
        insert!(scope, anchor, policy, controls, frozen, eligible, wait_ms)

      [[prior, nil, _, "removed"]] ->
        # A new material change may arrive before the withdrawal wake.
        # Settle the prior generation and process the change exactly as
        # if the deadline worker had already run.
        :ok = choose!(prior, nil)
        refreshed = [id, revision, cursor, NotificationOmission.ceiling(id)]
        evaluate!(refreshed, set, menu, anchor, material, controls, eligible, wait_ms)

      [[prior, outcome, due, _]] ->
        if is_nil(outcome) and not DateTime.before?(NotificationScheduler.now(), due) do
          choose!(prior, nil)
          prior
        else
          if outcome == "superseded" or
               (material > cursor and revision < 4 and unresolved?(id, prior, outcome)) do
            material = max(material, cursor)

            ceiling =
              if outcome in [nil, "superseded"] and
                   (is_nil(ceiling) or DateTime.before?(due, ceiling)), do: due, else: ceiling

            frozen = remaining!(id, frozen)

            if revision == 3 or frozen.alternatives == [] or is_nil(set[:approved]) or
                 set.approved.(frozen) do
              supersede!(prior)

              Repo.cached_query!(
                "UPDATE notification_choice_scopes SET revision=revision+1,material=$2 WHERE id=$1",
                [id, material]
              )

              insert!(
                [id, revision + 1, material, ceiling],
                anchor,
                policy,
                controls,
                frozen,
                eligible,
                wait_ms
              )
            else
              prior
            end
          else
            prior
          end
        end
    end
  end

  defp lookup(params, claims, complete) do
    case Repo.cached_query!(
           """
           SELECT id,revision,material,ceiling FROM notification_choice_scopes
           WHERE retired_at IS NULL AND kind=$1 AND episode=$2 AND critical >= $4 AND impacts @> $5::text[]
           AND impact_facts @> $6::text[]
           AND (partition=$3 OR (EXISTS (SELECT FROM notification_omissions o
             WHERE o.scope_id=notification_choice_scopes.id AND o.state IN ('waiting','expired')) AND NOT EXISTS (
             SELECT FROM jsonb_to_recordset($7) r(event_id uuid,fact text,recipient text,destination text)
             WHERE NOT EXISTS (SELECT FROM notification_choice_claims c
               WHERE c.scope_id=notification_choice_scopes.id AND c.event_id=r.event_id AND c.fact=r.fact
                 AND c.recipient=r.recipient AND c.destination=r.destination))))
           AND ($8 OR NOT EXISTS (SELECT FROM notification_selections d
             WHERE d.scope_id=notification_choice_scopes.id AND d.revision=notification_choice_scopes.revision
               AND d.outcome='superseded'))
           ORDER BY EXISTS (SELECT FROM notification_choice_claims c
             JOIN jsonb_to_recordset($7) r(event_id uuid,fact text,recipient text,destination text)
             USING(event_id,fact,recipient,destination) WHERE c.scope_id=notification_choice_scopes.id) DESC,
             EXISTS (SELECT FROM notification_selections d WHERE d.scope_id=notification_choice_scopes.id
               AND d.revision=notification_choice_scopes.revision AND d.outcome='superseded'),
             critical,cardinality(impacts),id LIMIT 1 FOR UPDATE
           """,
           params ++ [claims, complete]
         ).rows do
      [row] ->
        row

      [] ->
        nil
    end
  end

  defp create!(params, event, eligible, material) do
    [row] =
      Repo.cached_query!(
        """
        INSERT INTO notification_choice_scopes(kind,episode,partition,critical,impacts,impact_facts,anchor,first_eligible,material)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9) RETURNING id,revision,material,ceiling
        """,
        params ++ [event, eligible, material]
      ).rows

    row
  end

  defp claim!(id, rows) do
    # Eligibility can raise a shared impact's severity on the very same event.
    # Transfer that claim without invalidating other facts still using the old choice.
    old =
      Repo.cached_query!(
        """
        SELECT DISTINCT c.scope_id FROM notification_choice_claims c
        JOIN jsonb_to_recordset($2) r(event_id uuid,fact text,recipient text,destination text)
          USING(event_id,fact,recipient,destination) WHERE c.scope_id<>$1
        """,
        [id, rows]
      ).rows

    Repo.cached_query!(
      """
      INSERT INTO notification_choice_claims AS c(event_id,fact,recipient,destination,scope_id,eligible_at)
      SELECT event_id,fact,recipient,destination,$1,eligible_at FROM jsonb_to_recordset($2)
        r(event_id uuid,fact text,recipient text,destination text,eligible_at timestamptz)
      ON CONFLICT(event_id,fact,recipient,destination) DO UPDATE SET scope_id=excluded.scope_id,
        eligible_at=coalesce(c.eligible_at,excluded.eligible_at)
        WHERE c.scope_id<>excluded.scope_id OR c.eligible_at IS NULL
      """,
      [id, rows]
    )

    for [prior] <- old do
      Repo.cached_query!(
        """
        UPDATE notification_selections SET outcome='superseded'
        WHERE scope_id=$1 AND outcome IS NULL AND NOT EXISTS
          (SELECT FROM notification_choice_claims c
             JOIN notification_choice_scopes s ON s.id=c.scope_id
             LEFT JOIN notification_condition_heads h ON s.kind='condition' AND h.owner_id=s.episode
             WHERE c.scope_id=$1 AND (h.event_id IS NULL OR h.event_id=c.event_id))
        """,
        [prior]
      )
    end
  end

  # Already selected sends retain their own retry lifecycle. A replacement
  # settles its omitted baseline even while the replacement is outstanding.
  @doc false
  def remaining!(id, menu) do
    settled =
      Repo.cached_query!(
        """
        SELECT destination FROM notification_choice_sends WHERE scope_id=$1
        UNION
        SELECT o->>'destination' FROM notification_selections d,
          LATERAL jsonb_array_elements(d.dispositions->'omissions') o
        WHERE d.scope_id=$1 AND o->>'disposition'='replaced'
        """,
        [id]
      ).rows
      |> MapSet.new(&hd/1)

    reduce_menu(menu, settled)
  end

  @doc false
  def reduce_menu(menu, settled) do
    fallback = Enum.reject(menu.fallback, &(&1.destination in settled))

    alternatives =
      for a <- menu.alternatives,
          not Enum.any?(a.sends, &(&1.destination in settled)),
          do: %{a | omissions: Enum.reject(a.omissions, &(&1["destination"] in settled))}

    %{menu | fallback: fallback, alternatives: alternatives}
  end

  defp unresolved?(_, _, nil), do: true

  defp unresolved?(id, _prior, _) do
    Repo.cached_query!(
      """
      SELECT FROM notification_omissions o WHERE o.scope_id=$1 AND o.state='waiting'
        AND NOT EXISTS (SELECT FROM notification_selections d,
          LATERAL jsonb_array_elements(d.dispositions->'omissions') a
          WHERE d.scope_id=$1 AND a->>'destination'=o.destination AND a->>'disposition'='replaced')
      LIMIT 1
      """,
      [id]
    ).num_rows == 1
  end

  defp supersede!(prior) do
    Repo.cached_query!(
      "UPDATE notification_selections SET outcome='superseded' WHERE id=$1 AND outcome IS NULL",
      [prior]
    )
  end

  defp insert!(
         [scope, revision, material, ceiling],
         event,
         policy,
         controls,
         menu,
         eligible,
         wait
       ) do
    {snapshot, menu} = Map.pop(menu, :snapshot)
    material_stamp = if snapshot, do: Mondek.NotificationPublication.hash(snapshot.consumed)
    control_stamp = if snapshot, do: snapshot.control
    {publication, menu} = Map.pop(menu, :publication)
    deadline = DateTime.add(eligible, wait, :millisecond)
    deadline = if ceiling && DateTime.before?(ceiling, deadline), do: ceiling, else: deadline

    [[id]] =
      Repo.cached_query!(
        """
        INSERT INTO notification_selections(scope_id,revision,event_id,policy_revision,material,controls,menu,deadline,eligible,provider_revision,material_stamp,control_stamp)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12) RETURNING id
        """,
        [
          scope,
          revision,
          event,
          policy,
          material,
          controls,
          menu,
          deadline,
          eligible,
          publication,
          material_stamp,
          control_stamp
        ]
      ).rows

    if menu.alternatives == [] or revision == 4 or
         not DateTime.before?(NotificationScheduler.now(), deadline),
       do: choose!(id, nil)

    id
  end

  def choose!(id, vote, result \\ nil) do
    finalize!(id, vote, result, false)
  end

  def expire!(id), do: finalize!(id, nil, "timeout", true)

  defp finalize!(id, vote, result, due_only) do
    true = Repo.in_transaction?()

    case Repo.cached_query!(
           """
           SELECT s.id,d.menu,d.eligible,d.deadline,s.ceiling,d.revision,d.result,d.provider_revision FROM notification_choice_scopes s
           JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
           WHERE d.id=$1 AND d.outcome IS NULL FOR UPDATE OF s,d
           """,
           [id]
         ).rows do
      [] ->
        :stale

      [[scope, menu, first, deadline, ceiling, revision, prior_result, publication]] ->
        result =
          if prior_result == "removed" or Mondek.NotificationPublication.withdrawn?(publication),
            do: "removed",
            else: result

        if due_only and DateTime.before?(NotificationScheduler.now(), deadline),
          do: Repo.rollback(:not_due)

        fallback = %{"id" => "fallback", "sends" => menu["fallback"], "omissions" => []}

        selected =
          if result == "removed",
            do: fallback,
            else: Enum.find(menu["alternatives"], fallback, &(&1["id"] == vote))

        {selected, result} =
          if NotificationOmission.capacity?(scope, selected["omissions"]),
            do: {selected, result},
            else: {fallback, "quota"}

        preserve = revision > 0 and result in ~w(removed changed quota rescued)

        {selected, fallback} =
          if preserve do
            kept = NotificationOmission.preserve(scope, fallback)
            {kept, kept}
          else
            {selected, fallback}
          end

        [[outcome, decided_at]] =
          Repo.cached_query!(
            """
            WITH decision AS MATERIALIZED (SELECT clock_timestamp() AS at)
            UPDATE notification_selections d SET
              outcome=CASE WHEN at<deadline THEN $2::jsonb->>'id' ELSE 'fallback' END,
              dispositions=CASE WHEN at<deadline THEN $2 ELSE $3 END,
              finished_at=at,result=CASE WHEN at<deadline OR $4::text='removed' THEN $4 ELSE 'timeout' END
            FROM decision WHERE d.id=$1 AND d.outcome IS NULL RETURNING dispositions,finished_at
            """,
            [id, selected, fallback, result]
          ).rows

        if ceiling && not DateTime.before?(decided_at, ceiling),
          do: NotificationOmission.promote!(scope, decided_at)

        if not preserve and (revision > 0 or outcome["omissions"] != []),
          do: NotificationOmission.record!(scope, id, menu, outcome, first, ceiling)

        if Enum.any?(outcome["omissions"], &(&1["disposition"] in ~w(defer until_change))),
          do: NotificationOmission.refresh_ceiling!(scope)

        Repo.cached_query!(
          """
          INSERT INTO notification_choice_sends(scope_id,selection_id,recipient,destination,action)
          SELECT $1,$2,a->>'recipient',a->>'destination',a FROM jsonb_array_elements($3) a
          ON CONFLICT DO NOTHING
          """,
          [scope, id, outcome["sends"]]
        )

        # Reassessment can also settle an overdue decision in staging, before
        # the deadline worker sees it. Wake every joined event in either case.
        NotificationOmission.wake!(scope)
        :ok
    end
  end
end
