# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationWindowPlans do
  @moduledoc """
  Exercise the real collector discovery queries on indexed temporary copies.
  Leave the production queries in their owning modules.
  """
  alias Mondek.Repo

  def run do
    "mondek_routed_" <> _ = Repo.config()[:database]

    {:ok, result} =
      Repo.transaction(
        fn ->
          for table <- ~w(notification_windows notification_window_members) do
            Repo.query!(
              "CREATE TEMP TABLE #{table} (LIKE public.#{table} INCLUDING ALL) ON COMMIT DROP"
            )
          end

          Repo.query!("""
          INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,repair_done)
          SELECT gen_random_uuid(),convert_to(gen_random_uuid()::text,'UTF8'),'{}',now(),CASE WHEN n<=10 THEN 'open' ELSE 'sealed' END,n>20
          FROM generate_series(1,100020) n
          """)

          Repo.query!("""
          INSERT INTO notification_window_members(occurrence_id,obligation_id,incident_id,recipient,endpoint,
            attention_revision,version,epoch,partition_key,definition,job_id,window_id,first_at,deadline,due_at,estimated_bytes,state)
          SELECT gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),'ops','sink',1,1,1,partition_key,'{}',1,id,now(),now(),
            CASE WHEN repair_done THEN NULL ELSE now() END,500,CASE WHEN repair_done THEN 'ended' ELSE 'waiting' END
          FROM notification_windows
          """)

          Repo.query!("ANALYZE notification_windows")
          Repo.query!("ANALYZE notification_window_members")

          :ok =
            :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.capture/4, self())

          try do
            :ok = Mondek.NotificationCollection.tick()
          after
            :telemetry.detach(__MODULE__)
          end

          for kind <- [:due, :case_probe, :repair], into: %{} do
            sql = Process.delete(kind) || raise "missing #{kind} query"
            rows = Repo.query!("EXPLAIN (ANALYZE, BUFFERS) " <> sql).rows
            IO.puts(Enum.join(List.flatten(rows), "\n"))
            {kind, List.last(rows) |> hd()}
          end
        end,
        timeout: 60_000
      )

    result
  end

  def capture(_, _, %{query: sql}, pid) when pid == self() do
    cond do
      String.contains?(sql, "SELECT DISTINCT partition_key FROM") -> Process.put(:due, sql)
      String.contains?(sql, "SELECT DISTINCT ON (cm.case_id") -> Process.put(:case_probe, sql)
      String.contains?(sql, "NOT w.repair_done") -> Process.put(:repair, sql)
      true -> :ok
    end
  end

  def capture(_, _, _, _), do: :ok
end
