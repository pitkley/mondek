# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCaseProbeTest do
  use Mondek.DataCase, async: false
  alias Mondek.NotificationCaseProbe, as: Probe

  # Keep the previous pairwise predicate as a reference only on small inputs.
  @pairwise """
  SELECT DISTINCT ON (cm.case_id,m.recipient,m.endpoint,anchor.projection->>'revision',anchor.destination,m.definition->>'transport') m.occurrence_id::text
              FROM notification_window_members m
              JOIN occurrences anchor ON anchor.id=m.occurrence_id
              JOIN correlation_memberships cm ON cm.incident_id=m.incident_id AND cm.ended_at IS NULL
              JOIN correlation_cases c ON c.id=cm.case_id AND c.batching_enabled
              WHERE m.due_at IS NOT NULL AND NOT m.release_pending
                AND anchor.status='pending' AND anchor.projection->>'exact_case_eligible'='true'
                AND anchor.transport_expires_at IS NULL AND anchor.held_job_id IS NULL
                AND EXISTS(SELECT FROM correlation_memberships peer JOIN occurrences o
                  ON (o.incident_id=peer.incident_id OR o.condition_incident_id=peer.condition_incident_id)
                  WHERE peer.case_id=c.id AND peer.ended_at IS NULL AND peer.id<>cm.id AND o.status='pending'
                    AND o.projection->>'endpoint'=m.endpoint AND o.projection->>'recipient'=m.recipient
                    AND o.destination=anchor.destination AND o.message_version=1
                    AND o.transport_expires_at IS NULL AND o.held_job_id IS NULL
                    AND o.projection->>'revision'=anchor.projection->>'revision'
                    AND o.projection->>'exact_case_eligible'='true'
                    AND o.projection->>'purpose'='failure' AND o.projection->>'delivery_class'='routine'
                    AND o.projection->>'protected'='false' AND o.projection->>'episode' IS NULL
                    AND o.payload-'occurrence_id'=anchor.payload-'occurrence_id'
                    AND NOT EXISTS(SELECT FROM notification_window_members x WHERE x.occurrence_id=o.id
                      AND (x.release_pending OR x.frozen OR (x.due_at IS NULL AND NOT x.case_taken))))
              ORDER BY cm.case_id,m.recipient,m.endpoint,anchor.projection->>'revision',anchor.destination,m.definition->>'transport',m.first_at,m.occurrence_id LIMIT 50
  """

  test "grouped offers agree with pairwise discovery on mixed peers" do
    fixture(13, false, fn ->
      # Change the second peer in each case independently.
      mutate(2, "UPDATE occurrences SET payload=payload || '{\"other\":1}'")
      mutate(3, "UPDATE occurrences SET projection=projection || '{\"revision\":3}'")
      mutate(4, "UPDATE occurrences SET destination='webhook:other'")
      mutate(5, "DELETE FROM notification_window_members", "occurrence_id")
      mutate(6, "UPDATE notification_window_members SET frozen=true,due_at=NULL", "occurrence_id")
      mutate(7, "UPDATE notification_window_members SET release_pending=true", "occurrence_id")
      mutate(8, "UPDATE notification_window_members SET due_at=NULL", "occurrence_id")

      mutate(
        9,
        "UPDATE notification_window_members SET due_at=NULL,case_taken=true",
        "occurrence_id"
      )

      mutate(10, "DELETE FROM notification_window_members", "occurrence_id")

      mutate(
        10,
        "UPDATE occurrences SET condition_incident_id=incident_id,incident_id=NULL,condition_fact_id=gen_random_uuid()"
      )

      Repo.query!(
        "UPDATE correlation_memberships SET condition_incident_id=incident_id,incident_id=NULL WHERE incident_id=md5('20')::uuid"
      )

      mutate(11, "DELETE FROM notification_window_members", "occurrence_id")
      mutate(11, "UPDATE occurrences SET incident_id=md5('21')::uuid")
      mutate(12, "UPDATE occurrences SET held_job_id=42")

      Repo.query!(
        "UPDATE correlation_memberships SET ended_at=now() WHERE incident_id=md5('26')::uuid"
      )

      old = Repo.query!(@pairwise).rows |> Enum.map(&hd/1)
      ids = Repo.query!(Probe.page_sql(), [nil, false, 50]).rows |> Enum.map(&hd/1)
      rows = Repo.query!(Probe.groups_sql(), [ids, nil, nil]).rows
      assert length(old) == 4
      assert Enum.sort(old) == Enum.sort(for [_, id] <- rows, do: Ecto.UUID.load!(id))
    end)
  end

  for single <- [false, true] do
    test "refused groups cannot starve the next page, single case #{single}" do
      fixture(51, unquote(single), fn ->
        cursor = Probe.tick()
        assert length(jobs()) == 50
        first = MapSet.new(jobs())

        Repo.query!(
          "UPDATE oban_jobs SET state='completed' WHERE worker='Mondek.NotificationCaseProbe'"
        )

        assert %Probe{} = Probe.tick(cursor)
        assert [last] = jobs()
        refute MapSet.member?(first, last)
      end)
    end
  end

  test "one slow case does not consume the window in scheduled retry delays" do
    for slow <- 1..100 do
      # Hold the slow case fixed and refuse every offered group. Account
      # for the full delay the scheduler would use between successive pages.
      offers =
        Enum.reduce_while(1..30, {%Probe{}, 0, []}, fn _, {state, ms, seen} ->
          ids = Enum.take(Enum.to_list(((state.after_case || 0) + 1)..100//1), state.limit)
          result = if slow in ids, do: :timeout, else: Enum.map(ids, &[&1, &1])
          next = Probe.advance(state, ids, result)
          seen = if result == :timeout, do: seen, else: seen ++ ids

          if length(seen) == 99 do
            assert ms <= 20_000
            {:halt, seen}
          else
            {:cont, {next, ms + next.delay, seen}}
          end
        end)

      assert offers == Enum.to_list(1..100) -- [slow]
    end
  end

  defp jobs do
    Repo.query!(
      "SELECT args->>'occurrence_id' FROM oban_jobs WHERE worker='Mondek.NotificationCaseProbe' AND state='available'"
    ).rows
    |> List.flatten()
  end

  defp mutate(n, sql, column \\ "id") do
    Repo.query!(sql <> " WHERE " <> column <> "=md5($1)::uuid", [to_string(n * 2)])
  end

  defp fixture(n, single, fun) do
    assert {:ok, _} =
             Repo.transaction(fn ->
               for table <-
                     ~w(occurrences notification_window_members correlation_cases correlation_memberships) do
                 Repo.query!(
                   "CREATE TEMP TABLE #{table} (LIKE public.#{table} INCLUDING ALL) ON COMMIT DROP"
                 )
               end

               Repo.query!(
                 """
                 INSERT INTO correlation_cases(id,title,inserted_at,batching_enabled)
                 SELECT md5(i::text)::uuid,'test',now(),true FROM generate_series(1,$1::integer) i
                 """,
                 [if(single, do: 1, else: n)]
               )

               Repo.query!(
                 """
                 INSERT INTO correlation_memberships(id,incident_id,case_id,inserted_at)
                 SELECT gen_random_uuid(),md5(i::text)::uuid,md5((CASE WHEN $2 THEN 1 ELSE (i+1)/2 END)::text)::uuid,now()
                 FROM generate_series(1,$1::integer) i
                 """,
                 [n * 2, single]
               )

               Repo.query!(
                 """
                 INSERT INTO occurrences(id,incident_id,obligation_id,inserted_at,destination,payload,attention_revision,kind,status,projection)
                 SELECT md5(i::text)::uuid,md5(i::text)::uuid,gen_random_uuid(),now(),'webhook:sink',
                   jsonb_build_object('occurrence_id',i,'group',(i+1)/2),1,'firing','pending',
                   '{"recipient":"ops","endpoint":"sink","purpose":"failure","revision":2,"exact_case_eligible":true,"protected":false,"delivery_class":"routine"}'
                 FROM generate_series(1,$1::integer) i
                 """,
                 [n * 2]
               )

               Repo.query!("""
               INSERT INTO notification_window_members(occurrence_id,obligation_id,incident_id,recipient,endpoint,
                 attention_revision,version,epoch,partition_key,definition,job_id,first_at,deadline,due_at,estimated_bytes,state)
               SELECT id,obligation_id,incident_id,'ops','sink',1,1,1,'key',jsonb_build_object('transport',payload->>'group'),
                 row_number() over (),now(),now(),now(),500,'candidate' FROM occurrences
               """)

               fun.()
             end)
  end
end
