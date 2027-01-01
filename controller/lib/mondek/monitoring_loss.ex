# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringLoss do
  @moduledoc "Persisted monitoring gaps and operator episodes, independent of measured target health."
  import Ecto.Query
  require Mondek.Repo
  import Mondek.MonitoringMembership, only: [member: 1]

  alias Mondek.{
    Repo,
    Monitoring,
    MonitoringGap,
    MonitoringMembership,
    NotificationEvent,
    NotificationObligation,
    MonitoringIncident,
    Assignment,
    ResultStream,
    Runner,
    Occurrence,
    Control,
    Maintenance
  }

  @page_size 25
  @snapshot_limit 100

  # Caller must own a transaction; see docs/TRANSACTIONS-AND-LOCKS.md.
  # Never acquire a runner, assignment or measured-condition lock after this lock.
  # Ingestion already owns those locks; the sweep reads their committed projections.
  # Incident insertion implicitly takes KEY SHARE on its runner FK. Runner
  # writers use NO KEY UPDATE so this does not invert the explicit lock order.
  def lock!, do: Repo.query!("SELECT pg_advisory_xact_lock(774015)")

  # Single-runner reductions and routed delivery can overlap on unrelated
  # runners. Hold the sweep gate first, then serialize this runner. A hash
  # collision only adds contention. Never upgrade the shared gate.
  defp lock_runner!(runner_id) do
    Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774015)")

    Repo.cached_query!("SELECT pg_advisory_xact_lock(774015, hashtext($1::uuid::text))", [
      Ecto.UUID.dump!(runner_id)
    ])

    :ok
  end

  # Only an exclusive sweep or legacy reconciliation can introduce the
  # first coverage gap. While any exist a runner can observe coverage for
  # any of its sources, which can restore gaps across the entire inventory.
  @doc false
  def lock_runner_change!(runner_id) do
    lock_runner!(runner_id)

    if Repo.exists?(from g in MonitoringGap, where: like(g.scope_key, "coverage:%")) do
      lock_coverage!(runner_id)
      true
    else
      false
    end
  end

  defp lock_coverage!(runner_id) do
    # Look up sources AFTER waiting. Another observer could have added a
    # matching gap. Inventory is stable under 774015. Check all assignments
    # so the lock mode covers every report in a multi-assignment envelope.
    Repo.query!("SAVEPOINT coverage_mode")
    Repo.query!("SELECT pg_advisory_xact_lock_shared(774016)")

    writer? =
      Repo.exists?(
        from a in Assignment,
          join: g in MonitoringGap,
          on: g.scope_key == fragment("'coverage:' || ?", a.source_id),
          where: a.runner_id == ^runner_id and like(g.scope_key, "coverage:%")
      )

    if writer? do
      # Drop this shared lock before queueing for exclusive access. An
      # in-place upgrade can deadlock with a second observer. No domain
      # writes or decisions depend on the probe surviving this rollback.
      Repo.query!("ROLLBACK TO SAVEPOINT coverage_mode")
      Repo.query!("SELECT pg_advisory_xact_lock(774016)")
    end

    Repo.query!("RELEASE SAVEPOINT coverage_mode")
  end

  @doc false
  def lock_routed!(id) do
    # Owner identity only selects the lock. Read live state after locking.
    case Repo.one(
           from i in MonitoringIncident, where: i.id == ^id, select: {i.scope_kind, i.runner_id}
         ) do
      {"runner", runner} when is_binary(runner) ->
        lock_runner!(runner)

        # Routed work cannot create gaps. Its only cross-scope input is
        # the continued existence of a suppressing coverage gap. The
        # runner lock stabilizes those references before we inspect them.
        Repo.query!(
          """
          SELECT pg_advisory_xact_lock_shared(774016)
          WHERE EXISTS (SELECT FROM monitoring_gaps WHERE scope_key=$1
                        AND details->>'suppressed_by' IS NOT NULL)
          """,
          ["runner:" <> runner]
        )

      _ ->
        lock!()
    end
  end

  def lock_incident!(id) do
    lock!()
    Repo.get(MonitoringIncident, id) || Repo.rollback(:not_found)
  end

  @doc false
  def lock_delivery_incident!(id, at \\ nil) do
    incident = lock_incident!(id)
    at = at || Mondek.NotificationScheduler.now()
    # Dispatch must honor committed retirement/recovery immediately, including
    # the interval before the next sweep. Reads take no later assignment locks.
    if incident.status == "open" do
      if incident.scope_kind == "runner",
        do: reconcile_runner!(incident.runner_id, at),
        else: reconcile_coverage!(at)

      # A selection saved while delivery was off could not create new
      # snapshots. Split any still-unattempted mixed notice before admitting it.
      Repo.get!(MonitoringIncident, id) |> partition_pending!(at)
    else
      incident
    end
  end

  def grace_seconds, do: Application.get_env(:mondek, :monitoring_loss_grace_seconds, 120)
  def contact_seconds, do: Application.get_env(:mondek, :monitoring_contact_seconds, 60)

  def reconcile(at \\ nil) do
    # Each commit releases the runner before the next one and before the
    # exclusive coverage pass. Never upgrade a shared gate in an outer tx.
    if Repo.in_transaction?(), do: raise("monitoring sweep requires independent transactions")

    ids = Repo.all(from r in Runner, order_by: r.id, select: r.id)

    result =
      Enum.reduce_while(ids, :ok, fn id, :ok ->
        case sweep_transaction(fn -> reconcile_runner!(id, at) end) do
          {:ok, _} -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with :ok <- result do
      started = System.monotonic_time()

      result = sweep_coverage(at)

      :telemetry.execute(
        [:mondek, :monitoring_loss, :coverage],
        %{duration: System.monotonic_time() - started},
        %{}
      )

      result
    end
  end

  # An exclusive waiter behind a large admission also blocks later shared
  # requests. Avoid queueing it when no coverage work exists. Release the
  # shared gate before taking the exclusive one and recompute from scratch.
  defp sweep_coverage(at) do
    pending =
      sweep_transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock_shared(774015)")

        Repo.exists?(from g in MonitoringGap, where: like(g.scope_key, "coverage:%")) or
          Repo.exists?(
            from i in MonitoringIncident, where: i.scope_kind == "coverage" and i.status == "open"
          ) or
          Mondek.Coverage.potential_loss?()
      end)

    case pending do
      {:ok, true} ->
        sweep_transaction(fn ->
          lock!()
          reconcile_coverage!(at || Monitoring.now())
        end)

      {:ok, false} ->
        {:ok, []}

      error ->
        error
    end
  end

  defp sweep_transaction(fun) do
    Repo.transaction(fn ->
      Mondek.NotificationActivation.lock!()
      Maintenance.lock!(:shared)
      fun.()
    end)
  end

  @doc false
  def reconcile_runner!(runner_id, at, assignment_id \\ nil) do
    # Sweeps and withdrawal reductions read ownership but never restore
    # coverage. Even a matching source only needs a shared coverage lock.
    lock_runner!(runner_id)
    Repo.query!("SELECT pg_advisory_xact_lock_shared(774016)")

    if runner = Repo.get(Runner, runner_id),
      do: reconcile_loaded_runner!(runner, at || Monitoring.now(), assignment_id)
  end

  @doc false
  def reconcile_report!(%{runner_id: id} = assignment, %Runner{id: id} = runner, at) do
    coverage? = lock_runner_change!(id)

    if coverage? or not healthy_report?(assignment, runner, at) do
      reconcile_loaded_runner!(runner, at, assignment.id)
    end

    if coverage? and assignment.source_id != nil, do: observe_coverage!(assignment.source_id, at)
  end

  # Under the sweep and runner locks a healthy report has no loss work
  # only when the entire runner has neither gaps nor an open episode.
  # Check every active stream, including outputs omitted from this report.
  defp healthy_report?(assignment, runner, at) do
    scope = "runner:" <> runner.id

    with true <- Monitoring.fresh?(Monitoring.iso(runner.last_seen_at), contact_seconds(), at),
         [_ | _] = rows <-
           Repo.cached_query!(
             """
             SELECT current FROM result_streams
             WHERE assignment_id=$1 AND retired_at IS NULL
               AND NOT EXISTS (SELECT FROM monitoring_gaps WHERE scope_key=$2)
               AND NOT EXISTS (SELECT FROM monitoring_incidents WHERE scope_key=$2 AND status='open')
             """,
             [assignment.id, scope]
           ).rows do
      Enum.all?(rows, fn [current] -> knowledge(current, assignment, runner, at) == "fresh" end)
    else
      _ -> false
    end
  end

  defp reconcile_loaded_runner!(%Runner{id: runner_id} = runner, at, assignment_id) do
    scope = "runner:" <> runner_id
    previous = gaps(scope, assignment_id)

    query =
      from s in ResultStream,
        join: a in Assignment,
        on: a.id == s.assignment_id,
        where: a.runner_id == ^runner_id and is_nil(a.retired_at) and is_nil(s.retired_at),
        order_by: s.id,
        select: {s, a}

    query =
      if assignment_id, do: from([s, a] in query, where: a.id == ^assignment_id), else: query

    rows = Repo.all(query)

    keys = MapSet.new(Enum.map(rows, fn {s, _} -> s.id end))

    withdrew? =
      Enum.any?(previous, fn {key, gap} -> not MapSet.member?(keys, key) and due?(gap, at) end)

    for {stream, assignment} <- rows do
      current = stream.current
      gap = previous[stream.id]
      knowledge = knowledge(current, assignment, runner, at)
      offline? = not Monitoring.fresh?(Monitoring.iso(runner.last_seen_at), contact_seconds(), at)
      # Contact and newly uploaded cached evidence cannot close a measurement gap.
      restored? =
        knowledge == "fresh" and
          (is_nil(gap) or after?(current["source_at"], gap.since_at) or
             (gap.details["initial_knowledge"] == "awaiting" and not due?(gap, at)))

      if not offline? and restored? do
        if gap do
          MonitoringMembership.record_restoration!(gap, runner_evidence(stream))
          Repo.delete!(gap)
        end
      else
        reason =
          cond do
            offline? -> "control_contact_overdue"
            knowledge == "fresh" -> "awaiting_new_measurement"
            true -> knowledge
          end

        details = %{
          "key" => stream.id,
          "stream_id" => stream.id,
          "assignment_id" => assignment.id,
          "label" => stream.label || assignment.label,
          "source_id" => assignment.source_id,
          "source_key" => assignment.source_key,
          "environment" => stream.environment,
          "target" => stream.target,
          "knowledge" => reason,
          "observation_id" => current["observation_id"],
          "source_at" => current["source_at"],
          "coverage_id" => coverage_id(assignment, stream),
          "runner_id" => runner_id
        }

        details =
          if reason == "unavailable" and is_map(current["deferral"]),
            do: Map.put(details, "deferral", current["deferral"]),
            else: details

        # Startup/configuration adoption gets at least two scheduled executions.
        delay =
          if knowledge == "awaiting",
            do:
              max(
                grace_seconds(),
                ceil(2 * assignment.interval_seconds + assignment.timeout_seconds)
              ),
            else: grace_seconds()

        since = if offline?, do: DateTime.add(runner.last_seen_at, contact_seconds()), else: at
        put_gap!(gap, stream.id, scope, details, since, delay)
      end
    end

    for {key, _gap} <- previous,
        not MapSet.member?(keys, key),
        do: Repo.delete_all(from g in MonitoringGap, where: g.key == ^key)

    reduce_scope!(scope, "runner", runner_id, nil, runner.label || runner_id, at, withdrew?)
  end

  defp knowledge(c, a, r, at) do
    cond do
      c == %{} or c["generation"] != a.authorized_generation or c["session_id"] != r.session_id ->
        "awaiting"

      c["knowledge"] in ["unavailable", "stale"] ->
        c["knowledge"]

      not Monitoring.fresh?(c["source_at"], a.freshness_seconds, at) ->
        "stale"

      is_nil(c["confirmed_observation_id"]) ->
        "unavailable"

      true ->
        "fresh"
    end
  end

  defp reconcile_coverage!(at) do
    existing = Repo.all(from g in MonitoringGap, where: like(g.scope_key, "coverage:%"))
    scopes = Mondek.Coverage.loss_scopes(at, Enum.map(existing, & &1.key))
    by_key = Map.new(existing, &{&1.key, &1})
    current = Map.new(scopes, &{&1["id"], &1})

    for s <- scopes, s["status"] == "missing" do
      key = s["id"]

      details = %{
        "key" => key,
        "coverage_id" => key,
        "label" => Enum.join(Enum.uniq([s["check_label"], s["result_label"]]), " — "),
        "source_id" => s["source_id"],
        "source_key" => s["source_key"],
        "assignment_id" => nil,
        "environment" => s["environment"],
        "target" => %{
          "kind" => s["target_kind"],
          "key" => s["target_key"],
          "label" => s["target_label"]
        },
        "knowledge" => "no_selected_runner"
      }

      put_gap!(by_key[key], key, "coverage:" <> s["source_id"], details, at, grace_seconds())
    end

    # Merely selecting a runner is not restored coverage: wait for a current,
    # fresh declaration measurement. Keep the same missing-coverage episode while
    # the new runner prepares, connects and measures, without opening a duplicate.
    for gap <- existing do
      scope = current[gap.key]

      if is_nil(scope) or
           (scope["status"] == "observed" and after?(scope["latest_source_at"], gap.since_at)) do
        if scope, do: MonitoringMembership.record_restoration!(gap, coverage_evidence(scope))
        Repo.delete!(gap)
      else
        if scope["status"] != "missing" do
          Monitoring.change(gap, %{
            details:
              Map.merge(gap.details, %{
                "knowledge" => "awaiting_coverage_measurement",
                "source_key" => scope["source_key"]
              })
          })
        end
      end
    end

    source_ids =
      (Enum.map(scopes, & &1["source_id"]) ++
         Enum.map(existing, & &1.details["source_id"]) ++
         Repo.all(
           from i in MonitoringIncident,
             where: i.status == "open" and i.scope_kind == "coverage",
             select: i.source_id
         ))
      |> Enum.uniq()

    for source <- source_ids do
      withdrew? =
        Enum.any?(
          existing,
          &(&1.details["source_id"] == source and is_nil(current[&1.key]) and due?(&1, at))
        )

      reduce_scope!("coverage:" <> source, "coverage", nil, source, source, at, withdrew?)
    end
  end

  defp put_gap!(nil, key, scope, details, since, delay) do
    Repo.insert!(%MonitoringGap{
      key: key,
      scope_key: scope,
      details:
        details
        |> Map.put("initial_knowledge", details["knowledge"])
        |> Map.put("suppressed_by", existing_owner(key, scope, details)),
      since_at: since,
      ready_at: DateTime.add(since, delay)
    })
  end

  defp put_gap!(gap, _, _, details, _, _) do
    details =
      details
      |> Map.put("initial_knowledge", gap.details["initial_knowledge"])
      |> Map.put("suppressed_by", gap.details["suppressed_by"])

    details =
      if details["deferral"] && Map.has_key?(gap.details, "deferral_active"),
        do: Map.put(details, "deferral_active", gap.details["deferral_active"]),
        else: details

    if gap.details != details, do: Monitoring.change(gap, %{details: details}), else: gap
  end

  defp observe_coverage!(source, at) do
    if Repo.exists?(from g in MonitoringGap, where: g.scope_key == ^("coverage:" <> source)),
      do: reconcile_coverage!(at)
  end

  # Ownership belongs to this continuous gap, not to an entire runner episode.
  # Only original gaps can own another, so this cannot create suppression cycles.
  defp existing_owner(key, "coverage:" <> _, _) do
    Repo.one(
      from g in MonitoringGap,
        where:
          fragment("?->>'coverage_id'", g.details) == ^key and
            is_nil(fragment("?->>'suppressed_by'", g.details)),
        order_by: [asc: g.since_at, asc: g.key],
        limit: 1,
        select: g.identity
    )
  end

  defp existing_owner(_, _, %{"coverage_id" => nil}), do: nil

  defp existing_owner(_, _, details) do
    Repo.one(
      from g in MonitoringGap,
        where:
          g.key == ^details["coverage_id"] and
            is_nil(fragment("?->>'suppressed_by'", g.details)),
        select: g.identity
    )
  end

  defp gaps(scope, assignment_id) do
    query = from g in MonitoringGap, where: g.scope_key == ^scope

    query =
      if assignment_id,
        do: from(g in query, where: fragment("?->>'assignment_id'", g.details) == ^assignment_id),
        else: query

    Repo.all(query) |> Map.new(&{&1.key, &1})
  end

  defp due?(gap, at), do: DateTime.compare(gap.ready_at, at) != :gt
  defp after?(nil, _), do: false
  defp after?(%DateTime{} = value, since), do: DateTime.compare(value, since) == :gt

  defp after?(value, since) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> after?(date, since)
      _ -> false
    end
  end

  defp coverage_id(%{source_id: nil}, _), do: nil

  defp coverage_id(a, s),
    do:
      :crypto.hash(
        :sha256,
        Jason.encode!([
          a.source_id,
          a.source_key,
          s.result_key,
          s.environment,
          s.target["kind"],
          s.target["key"]
        ])
      )
      |> Base.encode16(case: :lower)

  # A reconciliation can wait on the loss lock behind a newer sweep.
  # An admitted interruption remains due until the gap itself disappears.
  defp active_gaps(incident, at),
    do: active_gaps(incident.scope_key, at, incident.active_gap_ids || [])

  defp active_gaps(scope, at, admitted),
    do:
      from(g in MonitoringGap,
        where:
          g.scope_key == ^scope and (g.ready_at <= ^at or g.identity in ^admitted) and
            fragment(
              "NOT EXISTS (SELECT 1 FROM monitoring_gaps owner WHERE owner.identity=(?->>'suppressed_by')::uuid)",
              g.details
            ),
        order_by: [asc: g.since_at, asc: g.key]
      )

  @doc "Explain the interruption separately from target health, including adopted coverage."
  def result_acknowledgement(stream_id, at) do
    query =
      from gap in MonitoringGap,
        left_join: owner in MonitoringGap,
        on: owner.identity == fragment("(?->>'suppressed_by')::uuid", gap.details),
        join: incident in MonitoringIncident,
        on: incident.scope_key == coalesce(owner.scope_key, gap.scope_key),
        where:
          gap.key == ^stream_id and coalesce(owner.ready_at, gap.ready_at) <= ^at and
            incident.status == "open",
        select: {incident, coalesce(owner.identity, gap.identity)}

    case Repo.one(query) do
      nil ->
        nil

      {incident, identity} ->
        if covered?(incident, identity, at),
          do: "This monitoring interruption is acknowledged separately from target health.",
          else:
            "This monitoring interruption is unacknowledged. Target health controls and flapping do not suppress monitoring loss."
    end
  end

  defp covered?(incident, identity, at) do
    Monitoring.acknowledgement_active?(incident, at) and
      (is_nil(incident.covered_gap_ids) or identity in incident.covered_gap_ids)
  end

  defp reduce_scope!(scope, kind, runner_id, source_id, label, at, withdrew?) do
    episode =
      Repo.one(from i in MonitoringIncident, where: i.scope_key == ^scope and i.status == "open")

    query = if episode, do: active_gaps(episode, at), else: active_gaps(scope, at, [])
    ids = Repo.all(from g in query, select: g.identity)
    count = length(ids)
    claims_changed? = count > 0 and kind == "runner" and refresh_deferrals!(query, at)
    members = if count == 0, do: [], else: Repo.all(from g in query, limit: @snapshot_limit)

    snapshot = Enum.map(members, &member/1)

    cond do
      count > 0 and is_nil(episode) ->
        incident =
          Repo.insert!(%MonitoringIncident{
            scope_key: scope,
            scope_kind: kind,
            runner_id: runner_id,
            source_id: source_id,
            label: label,
            opened_at: at,
            active_gap_ids: ids,
            member_count: count,
            member_snapshot: snapshot
          })

        MonitoringMembership.admit!(incident, query, ids)

        if Mondek.NotificationDelivery.enabled?(),
          do: plan_notices!(incident, ids, at, true)

      count > 0 ->
        changed = episode.active_gap_ids != ids

        if changed or episode.member_snapshot != snapshot or withdrew? or claims_changed? do
          previous = MapSet.new(episode.active_gap_ids || ids)
          added = Enum.reject(ids, &MapSet.member?(previous, &1))

          revision =
            episode.attention_revision + if(changed, do: 1, else: 0)

          covered = episode.covered_gap_ids && MapSet.new(episode.covered_gap_ids)
          remaining = covered && Enum.filter(ids, &MapSet.member?(covered, &1))

          updated =
            Monitoring.change(episode, %{
              active_gap_ids: ids,
              covered_gap_ids: remaining,
              attention_revision: revision,
              member_count: count,
              member_snapshot: snapshot,
              had_withdrawals: episode.had_withdrawals or withdrew?
            })

          updated =
            if remaining == [] and not is_nil(updated.acknowledgement_mode) do
              next = updated.acknowledgement_revision + 1

              control!(
                updated,
                "acknowledgement_ended",
                "All acknowledged interruptions ended",
                at,
                "Mondek",
                %{
                  acknowledgement_mode: "ended",
                  acknowledgement_revision: next
                }
              )

              Monitoring.change(updated, %{
                acknowledgement_mode: nil,
                acknowledged_until: nil,
                acknowledgement_revision: next
              })
            else
              updated
            end

          # A pre-scope episode has no saved identities. Adopt live gaps
          # without inventing a delivery or assigning them to old messages.
          admitted = if is_nil(episode.active_gap_ids), do: ids, else: added
          if admitted != [], do: MonitoringMembership.admit!(updated, query, admitted)
          if added != [], do: admit_notices!(updated, added, at)

          if changed and count < MapSet.size(previous) + length(added) do
            MonitoringMembership.retire_empty!(updated, ids)
            ended = MapSet.difference(previous, MapSet.new(ids))
            MonitoringMembership.discard_ended!(updated, MapSet.to_list(ended))
          end

          wake!(episode.id)
        end

      episode != nil ->
        close!(
          episode,
          if(withdrew? or episode.had_withdrawals,
            do: "scope_withdrawn",
            else: "monitoring_restored"
          ),
          at
        )

      true ->
        :ok
    end
  end

  defp admit_notices!(incident, ids, at) do
    # Keep new interruptions out of legacy revision-one gates, even when off.
    Repo.update_all(from(g in MonitoringGap, where: g.identity in ^ids),
      set: [notice_revision: incident.attention_revision]
    )

    if Mondek.NotificationDelivery.enabled?() do
      plan_notices!(incident, ids, at, false)
    end
  end

  defp plan_notices!(incident, ids, at, opening?) do
    if Mondek.NotificationPolicy.live?() do
      target = Mondek.NotificationDelivery.active_target()
      outcomes = for id <- ids, do: {target, :skipped, "routed", id, nil}
      NotificationEvent.record!("monitoring", incident.id, "loss:" <> Enum.min(ids), at, outcomes)
    else
      plan_installation_notices!(incident, ids, at, opening?)
    end
  end

  defp plan_installation_notices!(incident, ids, at, opening?) do
    # The saved scope remains useful for audit after a hold ends.
    group? =
      incident.acknowledgement_scope == "episode" or
        not Monitoring.acknowledgement_active?(incident, at)

    plans =
      for target <- Mondek.NotificationDelivery.active_targets() do
        existing =
          if group? and not opening?,
            do: MonitoringMembership.coalesce(incident, target, at)

        {target, existing}
      end

    # Read a bounded snapshot only once, and only for a new message.
    snapshot =
      cond do
        opening? ->
          incident

        Enum.any?(plans, fn {_, existing} -> is_nil(existing) end) ->
          batch_snapshot(incident, ids, at)

        true ->
          nil
      end

    outcomes =
      Enum.flat_map(plans, fn {target, existing} ->
        if existing do
          MonitoringMembership.link!(existing, ids, :coalesced)
          for id <- ids, do: {target, :covered, "coalesced", id, existing}
        else
          notice = occurrence!(snapshot, "firing", at, target, ids, group?)
          for id <- ids, do: {target, :created, "interruption", id, notice}
        end
      end)

    # Each new interruption is admitted exactly once. Use one stable member
    # of this admission as its key, independent of later split revisions.
    NotificationEvent.record!("monitoring", incident.id, "loss:" <> Enum.min(ids), at, outcomes)
  end

  # Only an unattempted notice can be replaced when a selection divides
  # its membership. Once attempted, retries keep the exact original evidence.
  defp partition_pending!(incident, at) do
    if incident.status == "open" and Monitoring.acknowledgement_active?(incident, at) and
         incident.acknowledgement_scope == "selected" and
         not is_nil(incident.covered_gap_ids) and
         length(incident.covered_gap_ids) < incident.member_count and
         Mondek.NotificationDelivery.enabled?() do
      covered = MapSet.new(incident.covered_gap_ids)

      pending =
        Repo.all(
          from o in Occurrence,
            where: is_nil(o.projection),
            where:
              o.monitoring_incident_id == ^incident.id and o.kind == "firing" and
                o.status == "pending",
            where: is_nil(o.transport_expires_at) or o.transport_expires_at > ^at,
            where: fragment("NOT EXISTS (SELECT 1 FROM attempts WHERE occurrence_id=?)", o.id),
            order_by: [o.attention_revision, o.id]
        )

      groups = MonitoringMembership.groups(active_gaps(incident, at), pending)

      Enum.reduce(pending, incident, fn notice, owner ->
        ids = Map.get(groups, notice.id, [])

        case Enum.split_with(ids, &MapSet.member?(covered, &1)) do
          {[_ | _] = held, [_ | _] = free} ->
            Monitoring.change(notice, %{status: "superseded"})
            discard_stale_members!(notice, incident, ids)

            updated =
              Monitoring.change(owner, %{attention_revision: owner.attention_revision + 2})

            for {revision, members} <- [
                  {owner.attention_revision + 1, held},
                  {updated.attention_revision, free}
                ] do
              snapshot = batch_snapshot(%{owner | attention_revision: revision}, members, at)
              child = occurrence!(snapshot, "firing", at, notice, members, false)
              NotificationEvent.split!(notice, child, members)
            end

            updated

          _ ->
            owner
        end
      end)
    else
      incident
    end
  end

  defp batch_snapshot(incident, ids, at) do
    query = active_gaps(incident, at)
    snapshot = Repo.all(from g in query, where: g.identity in ^ids, limit: @snapshot_limit)
    %{incident | member_snapshot: Enum.map(snapshot, &member/1), member_count: length(ids)}
  end

  defp refresh_deferrals!(query, at) do
    gaps = Repo.all(from g in query, where: not is_nil(fragment("?->'deferral'", g.details)))
    until_by_key = Mondek.DeferredOutput.covering_until(Enum.map(gaps, &member/1), at)

    gaps
    |> Enum.reduce(false, fn gap, changed? ->
      active? = not is_nil(until_by_key[gap.key])

      if gap.details["deferral_active"] != active? do
        Monitoring.change(gap, %{details: Map.put(gap.details, "deferral_active", active?)})
        true
      else
        changed?
      end
    end)
  end

  defp close!(incident, reason, at) do
    evidence = if reason == "monitoring_restored", do: closing_evidence(incident, at), else: []

    if incident.acknowledgement_mode do
      control!(incident, "acknowledgement_ended", "Incident ended: " <> reason, at, "Mondek", %{
        acknowledgement_mode: "ended",
        acknowledgement_revision: incident.acknowledgement_revision + 1
      })
    end

    incident =
      Monitoring.change(incident, %{
        status: "closed",
        closed_at: at,
        closure_reason: reason,
        closing_evidence: evidence,
        active_gap_ids: nil,
        covered_gap_ids: nil,
        acknowledgement_mode: nil,
        acknowledged_until: nil,
        acknowledgement_revision:
          incident.acknowledgement_revision + if(incident.acknowledgement_mode, do: 1, else: 0)
      })

    Repo.update_all(
      from(o in Occurrence,
        where: is_nil(o.projection),
        where:
          o.monitoring_incident_id == ^incident.id and o.kind == "firing" and
            o.status not in ["delivered", "expired"]
      ),
      set: [status: "superseded"]
    )

    MonitoringMembership.discard_ended!(incident, :all)
    wake!(incident.id)

    if Mondek.NotificationDelivery.enabled?() do
      originals = Mondek.NotificationOwnership.attempted(:monitoring_incident_id, incident.id)

      outcomes =
        Enum.flat_map(originals, fn original ->
          {snapshot, ids} = terminal_members(incident, original)
          notice = occurrence!(snapshot, "resolved", at, original, ids, false)

          # Legacy attempts cannot prove exact interruption membership.
          if ids == [] do
            [{original, :created, "legacy_closure", incident.id, notice}]
          else
            for id <- ids, do: {original, :created, "closure", id, notice}
          end
        end)

      NotificationEvent.record!("monitoring", incident.id, "closed", at, outcomes)
    end
  end

  defp terminal_members(incident, original) do
    # A legacy message has no provable IDs. Preserve its bounded snapshot
    # alongside any later exact batches without assigning it their evidence.
    prior =
      case MonitoringMembership.last_legacy_attempt(incident, original) do
        nil ->
          %{
            member_count: 0,
            member_snapshot: [],
            closing_evidence: [],
            closure_reason: "monitoring_restored"
          }

        legacy ->
          terminal_snapshot(incident, legacy)
      end

    exact = MonitoringMembership.attempted(incident, original, @snapshot_limit)
    restored? = exact.restored? and prior.closure_reason == "monitoring_restored"
    members = exact.members ++ prior.member_snapshot

    evidence =
      cond do
        not restored? -> []
        length(members) > @snapshot_limit -> exact.evidence
        true -> exact.evidence ++ prior.closing_evidence
      end

    snapshot = %{
      incident
      | member_snapshot: Enum.take(members, @snapshot_limit),
        member_count: length(exact.ids) + prior.member_count,
        closure_reason: if(restored?, do: "monitoring_restored", else: "scope_withdrawn"),
        closing_evidence: evidence
    }

    {snapshot, exact.ids}
  end

  # The incident's final membership can belong to a different destination.
  # Use only the last batch attempted for this recipient and evidence for
  # those members. Leave the incident's own history unchanged.
  defp terminal_snapshot(incident, original) do
    members = original.payload["member_snapshot"] || []
    key = if incident.scope_kind == "runner", do: "stream_id", else: "coverage_id"
    # A result can lose monitoring again during the same incident. Match
    # the interruption before selecting evidence, which only names the result.
    final_gaps = MapSet.new(incident.member_snapshot, &{&1[key], &1["since_at"]})

    ids =
      for member <- members,
          id = member[key],
          since = member["since_at"],
          MapSet.member?(final_gaps, {id, since}),
          into: MapSet.new(),
          do: id

    evidence = Enum.filter(incident.closing_evidence || [], &MapSet.member?(ids, &1[key]))

    %{
      incident
      | member_snapshot: members,
        member_count: original.payload["member_count"] || length(members),
        closing_evidence: evidence
    }
  end

  defp discard_stale_members!(notice, incident, live_ids) do
    ended =
      MapSet.difference(MapSet.new(MonitoringMembership.named_ids(notice)), MapSet.new(live_ids))

    if MapSet.size(ended) > 0,
      do: MonitoringMembership.discard_ended!(incident, MapSet.to_list(ended))
  end

  @doc false
  def replace_message!(previous, incident, gaps, at) do
    ids = Enum.map(gaps, & &1.identity)
    Monitoring.change(previous, %{status: "superseded"})

    snapshot = %{
      incident
      | attention_revision: previous.attention_revision,
        member_snapshot: Enum.map(Enum.take(gaps, @snapshot_limit), &member/1),
        member_count: length(ids)
    }

    successor = insert_message!(snapshot, "firing", at, previous, ids, previous)
    NotificationObligation.transfer!(previous, successor, ids)
    discard_stale_members!(previous, incident, ids)
    successor
  end

  defp occurrence!(incident, kind, at, original, ids, opening?) do
    notice = insert_message!(incident, kind, at, original, ids, nil)
    if opening?, do: MonitoringMembership.open!(notice)
    Monitoring.enqueue_notification!(notice)
    notice
  end

  defp insert_message!(incident, kind, at, original, ids, previous) do
    id = Ecto.UUID.generate()

    payload = %{
      "version" => 1,
      "occurrence_id" => id,
      "monitoring_incident_id" => incident.id,
      "incident_type" => "monitoring_loss",
      "kind" => kind,
      "created_at" => Monitoring.iso(at),
      "scope_kind" => incident.scope_kind,
      "runner_id" => incident.runner_id,
      "source_id" => incident.source_id,
      "attention_revision" => incident.attention_revision,
      "closure_reason" => incident.closure_reason,
      "member_count" => incident.member_count,
      "member_snapshot" => incident.member_snapshot,
      "closing_evidence" => incident.closing_evidence,
      "summary" =>
        "#{incident.member_count} affected monitoring result(s). Target health is tracked separately."
    }

    {payload, destination} =
      Mondek.NotificationDelivery.snapshot(
        payload,
        incident.label,
        payload["summary"],
        nil,
        original
      )

    notice =
      Repo.insert!(%Occurrence{
        id: id,
        obligation_id: previous && previous.obligation_id,
        message_version: if(previous, do: previous.message_version + 1, else: 1),
        gate_revision: if(previous, do: previous.gate_revision, else: 0),
        monitoring_incident_id: incident.id,
        transport_expires_at:
          if(kind == "firing" and is_struct(original, Occurrence),
            do: original.transport_expires_at
          ),
        kind: kind,
        attention_revision: incident.attention_revision,
        payload: payload,
        destination: destination,
        inserted_at: at
      })

    MonitoringMembership.link!(id, ids)
    notice
  end

  defp closing_evidence(%{scope_kind: "runner"} = incident, _at) do
    ids = Enum.map(incident.member_snapshot, & &1["stream_id"]) |> Enum.reject(&is_nil/1)

    Repo.all(from s in ResultStream, where: s.id in ^ids, order_by: s.id, limit: @snapshot_limit)
    |> Enum.map(&runner_evidence/1)
  end

  defp closing_evidence(incident, at) do
    ids = Enum.map(incident.member_snapshot, & &1["coverage_id"])

    Mondek.Coverage.monitoring_scopes(at, ids)
    |> Enum.take(@snapshot_limit)
    |> Enum.map(&coverage_evidence/1)
  end

  defp runner_evidence(s) do
    %{
      "stream_id" => s.id,
      "label" => s.label,
      "target" => s.target,
      "environment" => s.environment,
      "observation_id" => s.current["observation_id"],
      "source_at" => s.current["source_at"],
      "generation" => s.current["generation"],
      "health" => s.current["health"],
      "knowledge" => "fresh"
    }
  end

  defp coverage_evidence(scope) do
    %{
      "coverage_id" => scope["id"],
      "label" => scope["check_label"],
      "source_at" => scope["latest_source_at"],
      "knowledge" => "observed"
    }
  end

  def maintenance_windows(incident, at), do: elem(collection_holds(incident, at), 0)

  defp collection_holds(incident, at) do
    rows = Repo.all(active_gaps(incident, at)) |> Enum.map(&member/1)
    holds(rows, at)
  end

  defp holds(rows, at) do
    maintenance = Maintenance.active_for_rows(rows, at)
    deferred = Mondek.DeferredOutput.covering_until(rows, at)
    holds(rows, maintenance, deferred)
  end

  defp holds(rows, maintenance, deferred) do
    holds = Enum.map(rows, &{Map.get(maintenance, &1["key"], []), deferred[&1["key"]]})

    if Enum.all?(holds, fn {windows, until} -> windows != [] or not is_nil(until) end) do
      windows = Enum.flat_map(holds, &elem(&1, 0)) |> Enum.uniq_by(& &1.id)
      {windows, for({[], until} <- holds, do: until)}
    else
      {[], []}
    end
  end

  def delivery_eligibility(o, incident, at, mode \\ :inspect) do
    cond do
      o.status == "delivered" ->
        :delivered

      o.status in ["superseded", "expired"] or
          (o.kind != "resolved" and incident.status != "open") ->
        :superseded

      o.kind == "resolved" ->
        :eligible

      true ->
        query = active_gaps(incident, at)
        gaps = Repo.all(MonitoringMembership.live(query, o))
        decision = if gaps == [], do: :superseded, else: delivery_holds(gaps, incident, at)

        if mode == :dispatch and decision == :eligible and o.status == "pending" and
             not NotificationObligation.attempted?(o.id) do
          # Never infer the contents of an unlinked legacy notice.
          named = MonitoringMembership.named_ids(o)

          if named != [] and MapSet.new(named) != MapSet.new(gaps, & &1.identity),
            do: {:replace, gaps},
            else: :eligible
        else
          decision
        end
    end
  end

  @doc false
  def decision_gates(incident, ids, at, mode) do
    query = active_gaps(incident, at)
    query = from g in query, where: g.identity in ^ids

    gaps =
      cond do
        mode != :qualification ->
          Repo.all(query)

        incident.scope_kind == "runner" and length(ids) > 32 ->
          # Fresh outage tables can lack statistics. Avoid a nested loop
          # over the JSON stream key for the full dispatch. Both reads
          # still run under the same loss lock and eligibility timestamp.
          gaps = Repo.all(query)
          streams = Enum.map(gaps, & &1.details["stream_id"])

          active =
            Repo.all(
              from s in ResultStream,
                join: a in Assignment,
                on: a.id == s.assignment_id,
                where: s.id in ^streams and is_nil(s.retired_at) and is_nil(a.retired_at),
                select: s.id
            )
            |> MapSet.new()

          Enum.filter(gaps, &(&1.details["stream_id"] in active))

        true ->
          Repo.all(current_scope(query, incident.scope_kind))
      end

    rows = Enum.map(gaps, &member/1)
    maintenance = Maintenance.active_for_rows(rows, at)
    deferred = Mondek.DeferredOutput.covering_until(rows, at)
    lookup = fn members, _ -> holds(members, maintenance, deferred) end
    covered = incident.covered_gap_ids && MapSet.new(incident.covered_gap_ids)

    Map.new(gaps, fn gap ->
      {gap.identity, delivery_holds([gap], incident, at, lookup, covered, mode)}
    end)
  end

  # A committed retirement can precede the next loss sweep. Recheck
  # declarations without running a reducer (or creating legacy work) in
  # qualification. As in reconcile_loaded_runner!, take no assignment locks.
  defp current_scope(query, "runner") do
    from g in query,
      join: s in ResultStream,
      on: s.id == fragment("(?->>'stream_id')::uuid", g.details),
      join: a in Assignment,
      on: a.id == s.assignment_id,
      where: is_nil(s.retired_at) and is_nil(a.retired_at)
  end

  defp current_scope(query, "coverage") do
    declared =
      from d in Mondek.CoverageDeclaration,
        join: p in Mondek.SourceInventory,
        on: p.id == d.source_inventory_id,
        where: d.scope_resolved and is_nil(p.retired_at) and is_nil(p.resume_after_revision),
        select: d.scope_id

    from g in query, where: g.key in subquery(declared)
  end

  defp delivery_holds(gaps, incident, at) do
    delivery_holds(
      gaps,
      incident,
      at,
      &holds/2,
      incident.covered_gap_ids && MapSet.new(incident.covered_gap_ids)
    )
  end

  defp delivery_holds(gaps, incident, at, lookup, covered, mode \\ :comparison) do
    active = Monitoring.acknowledgement_active?(incident, at)

    uncovered =
      Enum.reject(gaps, fn gap ->
        active and (is_nil(covered) or MapSet.member?(covered, gap.identity))
      end)

    {windows, deferrals} =
      lookup.(Enum.map(if(uncovered == [], do: gaps, else: uncovered), &member/1), at)

    if uncovered != [] and windows == [] and deferrals == [] do
      :eligible
    else
      ack = length(uncovered) < length(gaps)

      gates =
        if(ack, do: ["acknowledgement"], else: []) ++
          if(windows != [], do: ["maintenance"], else: []) ++
          if(deferrals != [], do: ["deferral"], else: [])

      until =
        unless uncovered == [] and is_nil(incident.acknowledged_until) do
          # Named jobs wake on edits. Keep the installation worker's
          # periodic repair and recheck deferrals that can expire early.
          repair =
            if mode == :qualification and deferrals == [], do: [], else: [DateTime.add(at, 60)]

          (repair ++
             Enum.map(windows, & &1.ends_at) ++
             deferrals ++
             if(ack && incident.acknowledged_until, do: [incident.acknowledged_until], else: []))
          |> Enum.min(DateTime)
        end

      {:gated, gates, until}
    end
  end

  defp selection!(incident, at, scope, selected) do
    ids = Repo.all(from g in active_gaps(incident, at), select: g.identity)

    if length(ids) != incident.member_count or
         (not is_nil(incident.active_gap_ids) and incident.active_gap_ids != ids),
       do: Repo.rollback(:stale)

    if is_nil(incident.active_gap_ids),
      do: MonitoringMembership.admit!(incident, active_gaps(incident, at), ids)

    case {scope, selected} do
      {"episode", nil} ->
        {ids, nil}

      {"current", nil} when ids != [] ->
        {ids, ids}

      {"selected", [_ | _] = selection} ->
        chosen = MapSet.new(selection)
        matches = Enum.filter(ids, &MapSet.member?(chosen, &1))
        if length(matches) != length(selection), do: Repo.rollback(:stale)
        {ids, matches}

      _ ->
        Repo.rollback({:invalid, "Choose at least one current interruption or a valid scope."})
    end
  end

  def acknowledge(id, options, note, at \\ Monitoring.now(), actor \\ "Local operator") do
    with {:ok, _} <- Ecto.UUID.cast(id),
         :ok <- Monitoring.validate_acknowledgement_note(note),
         {:ok, mode, until, revisions} <-
           Monitoring.acknowledgement_options(
             if(is_map(options), do: Map.drop(options, ~w(scope gap_ids)), else: options),
             at
           ) do
      result =
        Repo.transaction(fn ->
          Mondek.NotificationActivation.lock!()
          incident = lock_incident!(id)

          if revisions &&
               (revisions["revision"] != incident.acknowledgement_revision or
                  revisions["attention_revision"] != incident.attention_revision),
             do: Repo.rollback(:stale)

          if incident.status != "open",
            do: Repo.rollback({:invalid, "Only an open incident can be acknowledged."})

          ended? = mode == "end"

          if ended? and (Map.has_key?(options, "scope") or Map.has_key?(options, "gap_ids")),
            do: Repo.rollback({:invalid, "End applies to the saved acknowledgement."})

          scope =
            if ended?,
              do: incident.acknowledgement_scope,
              else: Map.get(options, "scope", "current")

          {ids, covered} =
            if ended?,
              do: {incident.active_gap_ids, nil},
              else: selection!(incident, at, scope, options["gap_ids"])

          revision = incident.acknowledgement_revision + 1

          control!(
            incident,
            if(ended?, do: "acknowledgement_ended", else: "acknowledgement"),
            note,
            at,
            actor,
            %{
              acknowledgement_mode: if(ended?, do: "ended", else: mode),
              acknowledgement_revision: revision,
              loss_scope: scope,
              loss_gap_ids: covered,
              until: if(ended?, do: at, else: until)
            }
          )

          updated =
            Monitoring.change(incident, %{
              acknowledgement_mode: if(ended?, do: nil, else: mode),
              acknowledged_until: if(ended?, do: nil, else: until),
              acknowledgement_revision: revision,
              acknowledgement_scope: scope,
              active_gap_ids: ids,
              covered_gap_ids: covered,
              acknowledgement_note: note,
              acknowledged_by: actor
            })

          updated = partition_pending!(updated, at)
          wake!(id)
          Monitoring.public(updated)
        end)

      Monitoring.notify()
      result
    else
      :error -> {:error, :not_found}
      error -> error
    end
  end

  defp control!(incident, kind, reason, at, actor, attrs) do
    struct(
      Control,
      Map.merge(
        %{
          monitoring_incident_id: incident.id,
          kind: kind,
          reason: reason,
          actor: actor,
          inserted_at: at
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  def wake!(id),
    do:
      Repo.update_all(
        from(o in Occurrence,
          where: o.monitoring_incident_id == ^id and o.status in ["pending", "retrying"]
        ),
        inc: [gate_revision: 1]
      )

  def counts(at \\ Monitoring.now()) do
    {open, ack} =
      Repo.one(
        from i in MonitoringIncident,
          where: i.status == "open",
          select:
            {count(),
             filter(
               count(),
               (is_nil(i.covered_gap_ids) or
                  fragment("cardinality(?)", i.covered_gap_ids) == i.member_count) and
                 (i.acknowledgement_mode == "until_incident_ends" or
                    (i.acknowledgement_mode == "until" and i.acknowledged_until > ^at))
             )}
      )

    %{"open_count" => open, "acknowledged_count" => ack, "unacknowledged_count" => open - ack}
  end

  defmacrop acknowledged(i, at) do
    quote do
      fragment(
        "COALESCE((? IS NULL OR cardinality(?)=?) AND ?='open' AND (?='until_incident_ends' OR (?='until' AND ?>?)), false)",
        unquote(i).covered_gap_ids,
        unquote(i).covered_gap_ids,
        unquote(i).member_count,
        unquote(i).status,
        unquote(i).acknowledgement_mode,
        unquote(i).acknowledgement_mode,
        unquote(i).acknowledged_until,
        unquote(at)
      )
    end
  end

  def list(params \\ %{}, at \\ Monitoring.now()) do
    params = Map.put_new(params, "status", "open")
    query = from(i in MonitoringIncident)

    query =
      if params["status"] in ["open", "closed"],
        do: from(i in query, where: i.status == ^params["status"]),
        else: query

    query =
      if is_binary(params["source_id"]) and params["source_id"] != "",
        do: from(i in query, where: i.source_id == ^params["source_id"]),
        else: query

    query =
      case Ecto.UUID.cast(params["runner_id"]) do
        {:ok, id} -> from i in query, where: i.runner_id == ^id
        _ -> if params["runner_id"] in [nil, ""], do: query, else: from(i in query, where: false)
      end

    query =
      case Mondek.OverviewFilters.params(params)["search"] do
        nil ->
          query

        search ->
          from i in query,
            where:
              fragment(
                """
                strpos(lower(concat_ws(' ', ?, ?, ?)), lower(?)) > 0 OR EXISTS (
                  SELECT 1 FROM unnest(?) AS member
                  WHERE strpos(lower(concat_ws(' ', member->>'label', member->>'environment',
                    member->'target'->>'label', member->'target'->>'key')), lower(?)) > 0
                )
                """,
                i.label,
                i.source_id,
                i.runner_id,
                ^search,
                i.member_snapshot,
                ^search
              )
      end

    query =
      case params["acknowledgement"] do
        "acknowledged" -> from i in query, where: acknowledged(i, ^at)
        "unacknowledged" -> from i in query, where: not acknowledged(i, ^at)
        _ -> query
      end

    query =
      case params["opened_since"] do
        %DateTime{} = since -> from i in query, where: i.opened_at >= ^since
        _ -> query
      end

    total = Repo.aggregate(query, :count)
    page = if params["unclamped"], do: params["page"] || 1, else: page(params["page"], total)

    ordered =
      if params["priority_order"] == true,
        do:
          from(i in query,
            order_by: [asc: fragment("CASE WHEN ?='open' THEN 0 ELSE 1 END", i.status)]
          ),
        else: query

    items =
      Repo.all(
        from i in ordered,
          order_by: [
            asc: fragment("CASE WHEN ? THEN 1 ELSE 0 END", acknowledged(i, ^at)),
            asc: fragment("CASE WHEN ?='open' THEN 0 ELSE 1 END", i.status),
            asc: i.opened_at,
            asc: i.id
          ],
          limit: @page_size,
          offset: ^((page - 1) * @page_size)
      )

    Map.merge(counts(at), %{
      "items" => present_incidents(items, at),
      "total" => total,
      "page" => page,
      "page_size" => @page_size
    })
  end

  @doc false
  def present_incidents(items, at) do
    runner_ids = Enum.map(items, & &1.runner_id) |> Enum.reject(&is_nil/1)

    runners =
      Repo.all(from r in Runner, where: r.id in ^runner_ids) |> Map.new(&{&1.id, &1.label})

    Enum.map(items, fn i ->
      Mondek.IncidentPresentation.loss(Monitoring.public(i), at, runners[i.runner_id])
    end)
  end

  def detail(id, at \\ Monitoring.now(), params \\ %{}) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         %MonitoringIncident{} = incident <- Repo.get(MonitoringIncident, id) do
      members =
        if incident.status == "open" do
          query = active_gaps(incident, at)
          total = Repo.aggregate(exclude(query, :order_by), :count)

          page =
            if params["unclamped"],
              do: params["members_page"] || 1,
              else: page(params["members_page"], total)

          %{
            "items" =>
              Repo.all(from g in query, limit: @page_size, offset: ^((page - 1) * @page_size))
              |> Enum.map(fn gap ->
                covered = covered?(incident, gap.identity, at)

                Map.merge(member(gap), %{"gap_id" => gap.identity, "acknowledged" => covered})
              end),
            "total" => total,
            "page" => page,
            "page_size" => @page_size
          }
        else
          %{
            "items" => incident.member_snapshot,
            "total" => length(incident.member_snapshot),
            "affected_total" => incident.member_count,
            "truncated" => incident.member_count > length(incident.member_snapshot),
            "page" => 1,
            "page_size" => @snapshot_limit
          }
        end

      occurrences = from o in Occurrence, where: o.monitoring_incident_id == ^id
      controls = from c in Control, where: c.monitoring_incident_id == ^id

      runner = incident.runner_id && Repo.get(Runner, incident.runner_id)

      Monitoring.public(incident)
      |> Mondek.IncidentPresentation.loss(at, runner && runner.label)
      |> Map.merge(%{
        "members" => members,
        "occurrences" =>
          Repo.all(from o in occurrences, order_by: [desc: o.inserted_at, desc: o.id], limit: 100)
          |> Monitoring.inspect_occurrences(at),
        "controls" =>
          Repo.all(from c in controls, order_by: [desc: c.inserted_at, desc: c.id], limit: 100)
          |> Enum.map(&Monitoring.public/1),
        "limits" => %{
          "occurrences" => %{
            "total" => Repo.aggregate(occurrences, :count),
            "shown" => min(100, Repo.aggregate(occurrences, :count))
          },
          "controls" => %{
            "total" => Repo.aggregate(controls, :count),
            "shown" => min(100, Repo.aggregate(controls, :count))
          }
        }
      })
    else
      _ -> nil
    end
  end

  defp page(value, total) do
    number =
      case Integer.parse(to_string(value || "1")) do
        {n, ""} when n > 0 -> n
        _ -> 1
      end

    min(number, max(1, ceil(total / @page_size)))
  end

  def prune!(cutoff, limit) do
    terminal = """
    SELECT i.id FROM monitoring_incidents i WHERE i.status='closed' AND i.closed_at < $1
    AND NOT EXISTS (SELECT 1 FROM occurrences o WHERE o.monitoring_incident_id=i.id AND o.status NOT IN ('delivered','superseded','suppressed', 'expired'))
    AND NOT EXISTS (SELECT 1 FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.monitoring_incident_id=i.id AND j.state NOT IN ('completed','cancelled','discarded'))
    ORDER BY i.closed_at,i.id LIMIT $2
    """

    ids = Repo.query!(terminal, [cutoff, limit]).rows |> List.flatten()

    Repo.query!(
      "DELETE FROM attempts WHERE occurrence_id IN (SELECT id FROM occurrences WHERE monitoring_incident_id = ANY($1::uuid[]))",
      [ids]
    )

    Repo.query!("DELETE FROM monitoring_incidents WHERE id = ANY($1::uuid[])", [ids])
    length(ids)
  end
end
