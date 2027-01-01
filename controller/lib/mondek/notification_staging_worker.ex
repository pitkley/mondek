# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationStagingWorker do
  @moduledoc """
  Durable handoff from a live transition or a later eligibility check.
  A replay uses the same obligations. No receiver I/O runs on this queue.
  """
  use Oban.Worker, queue: :notification_staging, max_attempts: 20

  require Mondek.Repo

  alias Mondek.{
    NotificationDecision,
    NotificationPolicy,
    NotificationQualification,
    NotificationUrgency,
    Repo
  }

  def enqueue!(event) do
    # Capture and comparison already own the decision row. A concurrent
    # change after the worker reads its version needs exactly one more pass.
    id = Ecto.UUID.dump!(event)

    [[kind, active, revision, evidence]] =
      Repo.cached_query!(
        """
          UPDATE notification_decision_work w SET staging_version=staging_version+1
          WHERE event_id=$1 RETURNING kind, EXISTS (
            SELECT FROM oban_jobs WHERE id=w.staging_job AND state IN ('available','scheduled','executing','retryable')),
            policy_revision, CASE WHEN kind <> 'monitoring' THEN evidence END
        """,
        [id]
      ).rows

    unless active do
      queue =
        if kind == "monitoring", do: monitoring_queue(id), else: health_queue(revision, evidence)

      schedule!(event, queue, 0, nil)
    end
  end

  defp health_queue(revision, evidence) do
    project = Mondek.NotificationPolicyCache.capture_project!(revision)

    if NotificationDecision.immediate_health?(project, evidence),
      do: :notification_staging_immediate,
      else: :notification_staging
  end

  # Every interruption within a monitoring event has the same native loss
  # selector. The most urgent mapped recipient sets staging priority only.
  # All disclosure and delivery decisions are checked again under guard.
  defp monitoring_queue(id) do
    [[revision, selector]] =
      Repo.cached_query!(
        """
        SELECT policy_revision, evidence #> '{facts,0,supporters,0,selector}'
        FROM notification_decision_work WHERE event_id=$1
        """,
        [id]
      ).rows

    {_, project} = NotificationPolicy.compiled!(revision)

    if selector &&
         Enum.any?(NotificationDecision.recipients(project, selector), fn recipient ->
           NotificationUrgency.loss(project.urgency, selector, recipient).urgency == "immediate"
         end),
       do: :monitoring_staging_immediate,
       else: :monitoring_staging
  end

  @doc false
  def schedule!(event, queue, offset, version, terminal \\ nil, yield_to_page \\ false) do
    args =
      if is_nil(terminal), do: %{event_id: event}, else: %{event_id: event, terminal: terminal}

    # Leave the loss lock available to the first Immediate admission.
    opts = if yield_to_page, do: [schedule_in: 1], else: []
    job = new(args, [queue: queue] ++ opts) |> Oban.insert!()

    Repo.cached_query!(
      """
      UPDATE notification_decision_work
      SET staging_job=$2, staging_offset=$3, staging_pass_version=$4 WHERE event_id=$1
      """,
      [Ecto.UUID.dump!(event), job.id, offset, version]
    )
  end

  # Only in-process fixtures can supply reviewed menus during development.
  # Oban arguments and installed manifests cannot activate this path.
  @doc false
  def stage_choices(event, groups, material, controls, wait_ms \\ 2000) when wait_ms in 1..2000 do
    NotificationQualification.stage_choices(event, {groups, material, controls, wait_ms, nil})
  end

  @doc false
  def reserve_choices!(c, episode, candidates, {groups, material, controls, wait_ms, publication}) do
    project = Mondek.NotificationChoiceGroup.compile!(c.project, groups)
    kind = if c.kind == "individual", do: :individual, else: :condition
    input = %{kind: kind, episode_id: episode, event_ids: [c.id], facts: c.evidence["facts"]}
    [set] = Mondek.NotificationPartitions.plan(c.revision, project, project, [input], c.available)
    keys = MapSet.new(candidates, fn {p, _} -> {p["fact"], p["recipient"], p["destination"]} end)

    for menu <- Mondek.NotificationOmission.menus(set) do
      required =
        for fact <- menu.fact_ids, a <- menu.fallback, do: {fact, a.recipient, a.destination}

      if Enum.any?(required, &(&1 in keys)) and
           (not is_map(material) or Mondek.NotificationPublication.approved?(material, menu, c)) do
        partition = partition(set, menu, groups)

        set = Map.put(set, :eligible_keys, keys)

        {set, material} =
          if is_map(material) do
            revision = Mondek.NotificationChoiceRevision.capture(c, menu, material)

            approved = fn reduced ->
              projected = %{menu | fallback: reduced.fallback, alternatives: reduced.alternatives}
              Mondek.NotificationPublication.approved?(material, projected, c, menu)
            end

            {Map.merge(set, %{snapshot: revision, approved: approved}), 0}
          else
            {set, material}
          end

        Mondek.NotificationSelection.reserve!(
          set,
          Map.put(pin(menu, groups), :publication, publication),
          partition,
          material,
          controls,
          c.at,
          wait_ms,
          Enum.all?(required, &(&1 in keys))
        )
      end
    end
  end

  @doc false
  def inherit!(set, menu, groups, scope) do
    Mondek.NotificationSelection.inherit!(set, menu, partition(set, menu, groups), scope)
  end

  # Keep private grants in the ledger only. The policy revision identifies the
  # immutable endpoint fingerprints, even after the fixture process exits.
  @doc false
  def pin(menu, groups) do
    group = Enum.find(groups, &(&1["id"] == menu.id))

    menu
    |> Map.put(:grants, group["selectable"])
    |> Map.put(:owners, Enum.uniq(Enum.map(menu.fallback, & &1.recipient)))
  end

  defp partition(set, menu, groups) do
    kind = elem(set.identity, 1)

    grants =
      for group <- groups,
          group["id"] in menu.group_ids,
          grant <- group["selectable"],
          do: Map.delete(grant, "id")

    owners =
      Enum.sort(for action <- menu.fallback, do: {action.recipient, action.destination})

    group =
      if kind == :individual, do: menu.id, else: Mondek.NotificationPartitions.effects(menu)

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({group, owners, Enum.sort(Enum.uniq(grants))}, [
        :deterministic
      ])
    )
  end

  @impl true
  def perform(%Oban.Job{id: job, args: %{"event_id" => event}}) do
    id = Ecto.UUID.dump!(event)

    case Repo.cached_query!(
           """
           SELECT w.policy_revision,w.staging_version,w.kind,
                  pinned.live AND active.live
           FROM notification_decision_work w
           JOIN notification_policy_snapshots pinned ON pinned.revision=w.policy_revision
           CROSS JOIN notification_policy_pointer p
           JOIN notification_policy_snapshots active ON active.revision=p.revision
           WHERE w.event_id=$1 AND w.staging_job=$2
           """,
           [id, job]
         ).rows do
      [[revision, _, "monitoring", _]] ->
        Mondek.NotificationPolicyCache.warm!(revision)
        result(NotificationQualification.stage_page(event, job))

      [[revision, version, kind, live]] ->
        case stage(event, revision, kind, live) do
          :ok ->
            case Repo.cached_query!(
                   "UPDATE notification_decision_work SET staging_job=NULL WHERE event_id=$1 AND staging_job=$2 AND staging_version=$3",
                   [id, job, version]
                 ).num_rows do
              1 -> :ok
              0 -> {:snooze, 0}
            end

          other ->
            other
        end

      [] ->
        :ok
    end
  end

  defp stage(event, revision, kind, live) do
    if live do
      Mondek.NotificationPolicyCache.warm!(revision)

      if kind == "individual" do
        result(NotificationQualification.stage_individual(event))
      else
        result(NotificationQualification.stage(event))
      end
    else
      :ok
    end
  end

  defp result({:ok, _}), do: :ok
  defp result({:error, :stale_notification_config}), do: {:snooze, 1}
  defp result({:error, :unknown_event}), do: :ok
  defp result({:error, reason}), do: {:error, reason}
end
