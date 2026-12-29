# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_replay_examples.exs", __DIR__)

defmodule NotificationChoiceCapacity do
  alias Mondek.{
    NotificationReplayExamples,
    NotificationPartitions,
    NotificationProject,
    NotificationProvider
  }

  def run do
    {manifest, [base | _]} = NotificationReplayExamples.fixtures()
    project = NotificationProject.compile_preview!(manifest)
    available = MapSet.new(project.selected)
    [fact] = base.event.facts
    [pin] = fact["supporters"]

    for size <- [1, 500] do
      ids = for i <- 1..size, do: "stream-#{i}"
      pins = for id <- ids, do: %{pin | "id" => "output:" <> id, "incident_id" => id}
      event = %{base.event | kind: :condition, facts: [%{fact | "supporters" => pins}]}

      evidence = %{
        contributions:
          Map.new(ids, fn id -> {id, %{base.evidence.contributions["a"] | stream_id: id}} end),
        rows: Map.new(ids, fn id -> {{id, "copy"}, base.evidence.rows[{"a", "copy"}]} end)
      }

      for i <- 0..100 do
        start = System.monotonic_time(:microsecond)

        [%{decisions: [menu]}] =
          plans = NotificationPartitions.plan(1, project, project, [event], available)

        planned = System.monotonic_time(:microsecond)

        {:ok, bytes, binding} =
          NotificationProvider.prepare(
            menu,
            base.profile,
            base.permissions,
            evidence,
            base.at,
            DateTime.add(base.at, 2)
          )

        prepared = System.monotonic_time(:microsecond)

        %{
          "facts" => %{"restore_point" => "verified"},
          "outcomes" => options,
          "request_id" => request
        } = Jason.decode!(bytes)

        [%{"handle" => handle}] = Enum.filter(options, &(&1["send"] == ["email_backup"]))

        reply =
          Jason.encode!(%{
            version: 1,
            request_id: request,
            choice: handle,
            reason: "redundancy_available"
          })

        received = System.monotonic_time(:microsecond)
        {:ok, votes, _, _} = NotificationProvider.reply(binding, reply, base.at)
        [%{sends: [%{destination: "mail"}]}] = NotificationPartitions.resolve(plans, votes)
        done = System.monotonic_time(:microsecond)

        if i > 0,
          do:
            IO.puts(
              "CHOICE " <>
                Jason.encode!(%{
                  contributors: size,
                  plan_us: planned - start,
                  prepare_us: prepared - planned,
                  resolve_us: done - received,
                  bytes: byte_size(bytes)
                })
            )
      end
    end
  end
end

NotificationChoiceCapacity.run()
