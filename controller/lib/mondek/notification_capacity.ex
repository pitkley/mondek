# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCapacity do
  @moduledoc """
  Size local producers around a durable policy change. Only the current file
  generation can admit work. Never wait for Oban inside the activation lock.
  A restarted producer is checked by dispatch before it can exceed its limit.
  """
  require Logger

  alias Mondek.{
    NotificationDecision,
    NotificationPolicy,
    NotificationQueues,
    NotificationRestrictions,
    NotificationTransactions,
    Repo
  }

  @drain_ms 1500

  def immediate(nil), do: []

  def immediate(%{choice_groups: groups} = project) do
    # Reserve a lane on every endpoint that can page, even if it is silent
    # in the fallback. Different groups can become eligible together.
    alternatives =
      for group <- groups,
          option <- group["alternatives"],
          send <- option["sends"],
          send["urgency"] == "immediate",
          do: send["destination"]

    Enum.uniq(immediate(Map.delete(project, :choice_groups)) ++ alternatives)
  end

  def immediate(project) do
    for route <- project.routes,
        route["match"]["urgency"] in [nil, "immediate"],
        Enum.any?(
          route["destinations"],
          &(&1 in project.recipients[route["recipient"]]["interrupting"])
        ),
        destination <- route["destinations"],
        uniq: true,
        do: destination
  end

  def limits(file, project, outstanding) do
    selected = if project, do: project.selected, else: file.active_ids
    urgent = immediate(project) ++ outstanding

    Map.new(NotificationQueues.producers(file), fn {id, {routine, _}} ->
      total = if selected == [id], do: 4, else: 2
      {routine, if(id in urgent, do: total - 1, else: total)}
    end)
  end

  defp current do
    case Repo.query!(
           "SELECT revision FROM notification_policy_snapshots JOIN notification_policy_pointer USING (revision) WHERE live"
         ).rows do
      [] -> nil
      [[revision]] -> elem(NotificationPolicy.compiled!(revision), 1)
    end
  end

  defp outstanding do
    Repo.query!("""
      SELECT DISTINCT projection->>'destination' FROM occurrences
      WHERE projection->>'delivery_class'='immediate'
        AND status IN ('pending','retrying','delivering')
    """).rows
    |> List.flatten()
  end

  # Mixed changes must be reviewed as separate durable commits. An unbounded
  # mapping cannot be revoked safely with only today's visible output IDs.
  def plan(old, project) do
    added = immediate(project) -- immediate(old)

    required = if old && added != [], do: revoked(old, project), else: []
    %{reserve: added, release: immediate(old) -- immediate(project), deny_first: required}
  end

  defp revoked(old, project) do
    mappings =
      for mapping <- old.mappings,
          not Enum.any?(project.mappings, fn next ->
            mapping["recipient"] == next["recipient"] and
              Map.take(mapping["match"], Map.keys(next["match"])) == next["match"]
          end),
          do: mapping["recipient"]

    retained = Map.new(Map.get(project, :choice_groups, []), &{&1["id"], &1["selectable"]})

    removed =
      for group <- Map.get(old, :choice_groups, []),
          grant <- group["selectable"],
          not Enum.any?(Map.get(retained, group["id"], []), fn next ->
            next["recipient"] == grant["recipient"] and
              Map.take(grant["match"], Map.keys(next["match"])) == next["match"]
          end),
          do: grant["recipient"]

    owners = for {id, owner} <- old.endpoints, project.endpoints[id] != owner, do: owner

    excluded =
      for block <- MapSet.difference(project.blocks, old.blocks),
          recipient <- disclosure_recipients(old, selector(block)),
          do: recipient

    Enum.sort(Enum.uniq(mappings ++ removed ++ owners ++ excluded))
  end

  defp disclosure_recipients(old, selector) do
    mappings = old.mappings ++ Mondek.NotificationChoices.grants(old)
    NotificationDecision.recipients(%{old | mappings: mappings}, selector)
  end

  defp selector("runner:" <> id), do: %{"kind" => "runner", "runner_id" => id}
  defp selector("coverage:" <> id), do: %{"kind" => "coverage", "coverage_source_id" => id}
  defp selector(output), do: Map.put(output, "kind", "health")

  defp denied?([]), do: true

  defp denied?(required) do
    blocked = NotificationRestrictions.by_scope(required)["*"] || []
    Enum.all?(required, &(&1 in blocked))
  end

  def change(project, commit, name \\ Oban) do
    serialized(fn ->
      file = Application.get_env(:mondek, :notification_destinations)
      old = current()
      plan = plan(old, project)

      cond do
        not is_map(file) ->
          {:error, :stale_review}

        plan.reserve != [] and NotificationTransactions.status().limit < 2 ->
          {:error, :insufficient_notification_capacity}

        not denied?(plan.deny_first) ->
          {:error, {:deny_first, plan.deny_first}}

        true ->
          try do
            with :ok <- prepare(file, old, project, name) do
              commit.()
            end
          after
            restore(file, name)
          end
      end
    end)
  end

  def verify!(project) do
    required = plan(current(), project).deny_first

    if required != [] do
      NotificationRestrictions.guard!(required)
      unless denied?(required), do: Repo.rollback({:deny_first, required})
    end
  end

  def reconcile(name \\ Oban) do
    case Application.get_env(:mondek, :notification_destinations) do
      file when is_map(file) -> serialized(fn -> restore(file, name) end)
      _ -> :ok
    end
  end

  defp serialized(fun) do
    case :global.trans({__MODULE__, self()}, fun, [node()], 0) do
      :aborted -> {:error, :capacity_busy}
      result -> result
    end
  end

  defp prepare(file, old, project, name) do
    if immediate(project) -- immediate(old) == [] do
      :ok
    else
      reserve(file, old, project, name)
    end
  end

  defp reserve(file, old, project, name) do
    pending = outstanding()
    before = limits(file, old, pending)
    after_limits = limits(file, project, pending)
    lower = Map.merge(before, after_limits, fn _, a, b -> min(a, b) end)
    pages = Enum.uniq(immediate(old) ++ immediate(project) ++ pending)

    NotificationTransactions.reserve(true)

    if active?(name) do
      remember(name, file, lower, immediate(old) ++ pending)
      set(name, lower)
    end

    wait(name, lower, pages, file, System.monotonic_time(:millisecond) + @drain_ms)
  end

  defp wait(name, limits, pages, file, deadline) do
    %{routine: count, limit: limit} = NotificationTransactions.status()
    permits = pages == [] or count < limit

    cond do
      permits and (not active?(name) or drained?(name, limits, pages, file)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :capacity_timeout}

      true ->
        Process.sleep(20)
        wait(name, limits, pages, file, deadline)
    end
  end

  defp drained?(name, limits, pages, file) do
    Enum.all?(NotificationQueues.producers(file), fn {id, {routine, page}} ->
      within?(name, routine, limits[routine]) and (id not in pages or within?(name, page, 1))
    end)
  end

  defp within?(name, queue, limit) do
    case Oban.check_queue(name, queue: queue) do
      %{limit: ^limit, running: running} -> length(running) <= limit
      _ -> false
    end
  end

  defp active?(name), do: Oban.config(name).queues != []

  defp restore(file, name) do
    project = current()
    pending = outstanding()

    # Fence dispatch before checking the running list. A newly queued
    # historical page cannot race an increase of the Routine limit.
    allowed = immediate(project) ++ pending

    running =
      if active?(name) do
        disable_removed(name, file, allowed)

        for {id, {_, page}} <- NotificationQueues.producers(file),
            not match?(%{running: []}, Oban.check_queue(name, queue: page)),
            do: id
      else
        []
      end

    pages = allowed ++ running

    if pages != [] and match?(%{limit: 1, reserved: false}, NotificationTransactions.status()) do
      Logger.warning(
        "Immediate and Routine notifications share one transaction permit. Increase the controller database pool to restore the reserve."
      )
    end

    NotificationTransactions.reserve(pages != [])

    if active?(name) do
      limits = limits(file, project, pending ++ running)
      remember(name, file, limits, allowed)
      set(name, limits)
    end

    :ok
  end

  defp disable_removed(name, file, allowed) do
    key = {__MODULE__, name}
    old = :persistent_term.get(key, %{})

    fenced =
      Enum.reduce(NotificationQueues.producers(file), old, fn {id, {_, page}}, acc ->
        if id in allowed, do: acc, else: Map.put(acc, page, nil)
      end)

    if old != fenced, do: :persistent_term.put(key, fenced)
  end

  defp remember(name, file, limits, pages) do
    allowed =
      Map.new(NotificationQueues.producers(file), fn {id, {routine, page}} ->
        {page, if(id in pages, do: {routine, limits[routine]})}
      end)

    state = Map.merge(limits, allowed)
    key = {__MODULE__, name}
    if :persistent_term.get(key, %{}) != state, do: :persistent_term.put(key, state)
  end

  def ready?(queue, name \\ Oban) do
    case Map.fetch(:persistent_term.get({__MODULE__, name}, %{}), queue) do
      :error -> true
      {:ok, nil} -> false
      {:ok, {routine, limit}} -> within?(name, routine, limit) and within?(name, queue, 1)
      {:ok, limit} -> within?(name, queue, limit)
    end
  end

  defp set(name, limits) do
    for {queue, limit} <- limits,
        %{limit: actual} <- [Oban.check_queue(name, queue: queue)],
        actual != limit,
        do: Oban.scale_queue(name, queue: queue, limit: limit, local_only: true)
  end
end
