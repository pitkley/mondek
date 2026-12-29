# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRoutingHealth do
  @moduledoc """
  One installation-wide, non-recursive operator notification. The private
  set contains only stable scope/reason digests. It survives worker restarts.
  Only the count and the fixed operator path leave the controller.
  """
  use Oban.Worker, queue: :notification_control, max_attempts: 5

  alias Mondek.{
    NotificationActivation,
    NotificationDelivery,
    NotificationPolicy,
    NotificationRestrictions,
    NotificationReviewInventory,
    NotificationRoutingPreview,
    NotificationScheduler,
    Repo
  }

  def tick do
    Repo.transaction(fn ->
      result =
        Repo.query!("""
        UPDATE notification_routing_health SET next_scan=now()+interval '10 seconds'
        WHERE next_scan<=now() AND EXISTS(
          SELECT FROM notification_policy_snapshots JOIN notification_policy_pointer USING(revision)
          WHERE live)
        """)

      if result.num_rows == 1, do: Oban.insert!(new(%{}))
    end)
  end

  def status do
    [[s]] = Repo.query!("SELECT state FROM notification_routing_health").rows

    %{
      count: issue_count(s),
      exhausted: s["exhausted"] || 0,
      admission_timeouts: s["admission_timeouts"] || false,
      status: s["status"] || "clear",
      attempts: s["attempts"] || 0,
      last_sent: s["last_sent"],
      due: s["due"]
    }
  end

  defp issue_count(s) do
    map_size(s["issues"] || %{}) + max(0, (s["exhausted"] || 0) - 1)
  end

  # Three hits on one window and one hit on three windows both count.
  # Each window stores only its latest three hits. No older window can
  # change the answer once three recent windows have been found.
  defp admission_health do
    [[repeated, released]] =
      Repo.query!("""
      SELECT count(*) >= 3, EXISTS (
        SELECT FROM notification_windows
        WHERE degraded AND admission_timeouts IS NOT NULL
          AND admission_timeouts[1] > statement_timestamp() - interval '5 minutes'
      ) FROM (
        SELECT admission_timeouts FROM notification_windows
        WHERE admission_timeouts IS NOT NULL
          AND admission_timeouts[1] > statement_timestamp() - interval '5 minutes'
        ORDER BY admission_timeouts[1] DESC LIMIT 3
      ) recent CROSS JOIN LATERAL unnest(recent.admission_timeouts) AS hit(at)
      WHERE hit.at > statement_timestamp() - interval '5 minutes'
      """).rows

    {repeated, released}
  end

  @impl true
  def perform(_) do
    with {:ok, inventory} <- NotificationReviewInventory.routing_health(),
         true <- NotificationPolicy.live?(inventory.revision),
         {policy, project} = NotificationPolicy.compiled!(inventory.revision) do
      file = Application.get_env(:mondek, :notification_destinations)
      current = if is_map(file), do: NotificationActivation.endpoint_identities(file), else: %{}

      available =
        for {id, key} <- policy.endpoints, current[id] == key, into: MapSet.new(), do: id

      issues =
        case inventory.scopes do
          :overflow -> %{"inventory_limit" => true}
          scopes -> NotificationRoutingPreview.issues(project, scopes, available)
        end

      issues =
        if Mondek.NotificationAdoption.outstanding?(),
          do: Map.put(issues, "legacy_disclosure", false),
          else: issues

      {exhausted, digest} = Mondek.ExhaustedNotifications.health()
      issues = if digest, do: Map.put(issues, "exhausted/" <> digest, false), else: issues

      %{"recipient" => recipient, "destination" => id} = project.operator

      issues =
        if id in available, do: issues, else: Map.put(issues, "operator_unavailable", false)

      case Repo.transaction(fn ->
             NotificationActivation.lock!()

             if NotificationPolicy.active_revision!() != policy.revision,
               do: Repo.rollback(:changed)

             [[prior]] =
               Repo.query!("SELECT state FROM notification_routing_health FOR UPDATE").rows

             NotificationRestrictions.guard!([recipient])
             allowed = id in available and NotificationRestrictions.by_scope([recipient]) == %{}
             at = NotificationScheduler.now()
             now = DateTime.to_unix(at)

             {repeated, released} = admission_health()

             issues =
               if repeated and released,
                 do: Map.put(issues, "admission_timeouts", false),
                 else: issues

             state =
               reconcile(prior, issues, now)
               |> Map.put("exhausted", exhausted)
               |> Map.put("admission_timeouts", repeated)

             cond do
               map_size(issues) == 0 ->
                 save(state)

               not allowed ->
                 save(Map.put(state, "status", "unavailable"))

               not NotificationDelivery.enabled?() ->
                 save(Map.put(state, "status", "paused"))

               is_nil(state["due"]) or now < state["due"] ->
                 save(state)

               state["attempts"] >= Application.get_env(:mondek, :notification_max_attempts, 100) ->
                 save(Map.put(state, "status", "exhausted"))

               true ->
                 token = Ecto.UUID.generate()

                 save(
                   Map.merge(state, %{
                     "status" => "sending",
                     "claim" => token,
                     "due" => now + 60,
                     "attempts" => state["attempts"] + 1
                   })
                 )

                 {NotificationDelivery.named_target(id), token, at, issue_count(state)}
             end
           end) do
        {:ok, {target, token, at, count}} ->
          result = NotificationDelivery.deliver_routing_summary(target, token, at, count)
          record(token, result)

        {:ok, :ok} ->
          :ok

        {:error, :changed} ->
          :ok

        {:error, _} ->
          {:snooze, 10}
      end
    else
      false -> :ok
      _ -> {:snooze, 10}
    end
  end

  defp save(state) do
    Repo.query!("UPDATE notification_routing_health SET state=$1", [state])
    :ok
  end

  defp record(token, result) do
    accepted =
      match?({:ok, :smtp}, result) or
        match?({:ok, {{_, code, _}, _, _}} when code in 200..299, result)

    Repo.transaction(fn ->
      [[s]] = Repo.query!("SELECT state FROM notification_routing_health FOR UPDATE").rows

      if s["claim"] == token do
        now = DateTime.to_unix(NotificationScheduler.now())

        if accepted do
          seen = for {id, true} <- s["issues"], do: id

          save(
            Map.merge(s, %{
              "status" => "accepted",
              "last_sent" => now,
              "sent" => s["issues"],
              "seen" => Enum.uniq((s["seen"] || []) ++ seen),
              "due" => nil,
              "claim" => nil,
              "collect_until" => nil
            })
          )
        else
          save(Map.merge(s, %{"status" => "failed", "due" => now + 60, "claim" => nil}))
        end
      end
    end)

    :ok
  end

  @doc false
  def reconcile(state, issues, now) do
    clear = state["clear_since"]
    state = if clear && now - clear >= 900, do: %{}, else: state

    cond do
      issues == %{} ->
        Map.merge(state, %{
          "issues" => %{},
          "status" => "clear",
          "clear_since" => clear || now,
          "collect_until" => nil,
          "due" => nil,
          "claim" => nil,
          "attempts" => 0
        })

      issues == state["sent"] ->
        Map.merge(state, %{
          "issues" => issues,
          "status" => "accepted",
          "clear_since" => nil,
          "collect_until" => nil,
          "due" => nil,
          "claim" => nil
        })

      issues == state["issues"] ->
        if state["status"] in ["paused", "unavailable"],
          do: Map.put(state, "status", "pending"),
          else: state

      true ->
        seen = MapSet.new(state["seen"] || [])
        urgent = Enum.any?(issues, fn {id, immediate} -> immediate and id not in seen end)
        first = state["collect_until"] || now + 30

        earliest =
          if urgent or is_nil(state["last_sent"]),
            do: first,
            else: max(first, state["last_sent"] + 3600)

        Map.merge(state, %{
          "issues" => issues,
          "due" => earliest,
          "status" => "pending",
          "collect_until" => first,
          "attempts" => 0,
          "clear_since" => nil,
          "claim" => nil
        })
    end
  end
end
