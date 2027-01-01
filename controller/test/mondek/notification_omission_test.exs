# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationOmissionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ChoiceFixture,
    NotificationDispatch,
    NotificationOmission,
    NotificationQualification,
    NotificationSelection
  }

  @moduletag :tmp_dir

  setup c do
    ChoiceFixture.dispatch(c.tmp_dir)
  end

  defp rows(sql), do: Repo.query!(sql).rows
  defp choose(id, vote), do: Repo.transaction(fn -> NotificationSelection.choose!(id, vote) end)

  defp omit(c, vote \\ "later") do
    assert {:ok, :ok} = choose(c.id, vote)
    [[id]] = rows("SELECT id FROM notification_omissions")
    id
  end

  # Fill the ledger without starting unrelated HTTP requests.
  defp fill(n, age, state) do
    Repo.query!(
      """
      WITH scopes AS (
        INSERT INTO notification_choice_scopes(kind,episode,partition,critical,impacts,anchor,first_eligible,material)
        SELECT kind,episode,int8send(i),critical,impacts,anchor,first_eligible,0
        FROM (SELECT * FROM notification_choice_scopes ORDER BY id LIMIT 1) s,
          generate_series(1,$1::integer) i RETURNING id,anchor
      ), decisions AS (
        INSERT INTO notification_selections(scope_id,event_id,revision,material,controls,policy_revision,menu,eligible,deadline,outcome)
        SELECT id,anchor,0,0,1,1,'{}',now(),now(),'silent' FROM scopes RETURNING scope_id,id
      )
      INSERT INTO notification_omissions(scope_id,selection_id,recipient,destination,action,state,created_at)
      SELECT scope_id,id,'ops','a','{}',$3,now()-$2::integer*interval '1 second' FROM decisions
      """,
      [n, age, state]
    )
  end

  test "two episodes compete for the last active slot across policy revisions", c do
    ChoiceFixture.additional(1)
    [[a], [b]] = rows("SELECT id FROM notification_selections ORDER BY id")
    fill(63, 120, "waiting")
    tasks = for id <- [a, b], do: Task.async(fn -> choose(id, "silent") end)
    assert [{:ok, :ok}, {:ok, :ok}] = Task.await_many(tasks)
    assert [[64]] = rows("SELECT count(*) FROM notification_omissions")
    assert [[1]] = rows("SELECT count(*) FROM notification_choice_sends")
    assert %{quota_fallbacks: 1} = NotificationOmission.diagnostics()

    assert [[event]] =
             rows("SELECT event_id::text FROM notification_selections WHERE result='quota'")

    assert {:ok, [page, _]} = NotificationQualification.stage(event)
    assert page.destination == "webhook:a"
    assert c.id == a
  end

  test "cancelled actions consume the rolling minute but not active capacity", c do
    fill(16, 0, "cancelled")
    assert {:ok, :ok} = choose(c.id, "later")
    assert [[1]] = rows("SELECT count(*) FROM notification_selections WHERE result='quota'")
    rows("UPDATE notification_omissions SET created_at=now()-interval '61 seconds'")
    ChoiceFixture.additional(1)
    [[next]] = rows("SELECT id FROM notification_selections WHERE outcome IS NULL")
    assert {:ok, :ok} = choose(next, "later")
    assert [[1]] = rows("SELECT count(*) FROM notification_omissions WHERE state='waiting'")
  end

  test "a release uses the original quota and authority even at capacity", c do
    omit(c, "silent")
    fill(63, 0, "waiting")
    assert {:ok, _} = Mondek.ChoiceSource.stage_choices(c.event, c.config.groups, 1, 1)
    assert [[64]] = rows("SELECT count(*) FROM notification_omissions")
    assert [[id]] = rows("SELECT selection_id FROM notification_choice_sends")
    assert id == c.id
  end

  test "withdrawal and restart alone leave an existing omission intact", c do
    omit(c)
    Mondek.ChoiceSource.publish(c.source, nil)
    Mondek.ChoiceSource.publish(c.source, c.config)
    assert {:ok, :stale} = NotificationDispatch.release(c.id, "timeout", :due)
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  test "a changed endpoint blocks the override without redirecting it", c do
    id = omit(c)
    Mondek.NotificationFanout.configure(c.tmp_dir, "http://127.0.0.1:12346")
    assert {:error, :ineligible} = NotificationOmission.send_now(c.event, id, c.id)
    assert [] == rows("SELECT FROM notification_choice_sends")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
  end

  test "history sweep preserves open silence and recent quota, then prunes the closed scope", c do
    id = omit(c, "silent")
    future = DateTime.add(DateTime.utc_now(), 90, :day)
    rows("UPDATE notification_selections SET finished_at=now()-interval '2 hours'")
    assert {:ok, %{deleted: %{notification_choices: 0}}} = Mondek.RetentionSweeper.sweep(future)
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert disposition(ingest(measurement("OK", 2))) == "current"
    assert {:error, :ineligible} = NotificationOmission.send_now(c.event, id, c.id)
    assert {:ok, _} = NotificationQualification.stage(c.event)
    assert [["cancelled"]] = rows("SELECT state FROM notification_omissions")
    assert {:ok, %{deleted: %{notification_choices: 0}}} = Mondek.RetentionSweeper.sweep(future)
    rows("UPDATE notification_omissions SET created_at=now()-interval '2 hours'")
    assert {:ok, %{deleted: %{notification_choices: 1}}} = Mondek.RetentionSweeper.sweep(future)
    assert [] == rows("SELECT FROM notification_omissions")
    assert [] == rows("SELECT FROM notification_selections")
  end

  test "rescue after withdrawal still reserves an untimed page", c do
    id = omit(c, "silent")
    next = c.id
    Mondek.ChoiceSource.publish(c.source, nil)
    assert {:ok, [page]} = NotificationOmission.send_now(c.event, id, next)
    assert page.destination == "webhook:a"
    assert [[true]] = rows("SELECT rescued_at IS NOT NULL FROM notification_omissions")
  end

  test "a contended quota releases fallback without waiting for the holder", c do
    parent = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(774031,hashtext($1))", [
            Jason.encode!(["ops", "a"])
          ])

          send(parent, :locked)

          receive do
            :release -> :ok
          after
            3000 -> :timeout
          end
        end)
      end)

    assert_receive :locked, 1000
    assert {:ok, :ok} = choose(c.id, "silent")
    send(holder.pid, :release)
    assert {:ok, :ok} = Task.await(holder)
    assert [["quota"]] = rows("SELECT result FROM notification_selections")
    assert [] == rows("SELECT FROM notification_omissions")
  end

  test "a double click promotes once and cannot override a receipt", c do
    id = omit(c, "silent")

    results =
      for _ <- 1..2, do: Task.async(fn -> NotificationOmission.send_now(c.event, id, c.id) end)

    assert [{:ok, :stale}, {:ok, [page]}] = Enum.sort(Task.await_many(results))
    assert page.destination == "webhook:a"
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    assert {:ok, :stale} = NotificationOmission.send_now(c.event, id, c.id)
    assert Repo.aggregate(Attempt, :count) == 1
    assert %{rescues: 1} = NotificationOmission.diagnostics()
    assert [] == rows("SELECT FROM notification_route_misses")
  end

  test "expiry wins over rescue without a duplicate or manual credit", c do
    id = omit(c)
    rows("UPDATE notification_omissions SET due_at=now()")
    task = Task.async(fn -> NotificationOmission.expire(id) end)
    assert {:ok, status} = NotificationOmission.send_now(c.event, id, c.id)
    assert status in [:stale, :due]
    Task.await(task)
    assert [[nil]] = rows("SELECT rescued_at FROM notification_omissions")
    assert [[1]] = rows("SELECT count(*) FROM notification_choice_sends")
    assert {:ok, [page, _]} = NotificationQualification.stage(c.event)
    assert {:ok, [^page, _]} = NotificationQualification.stage(c.event)
  end

  test "a held rescue leaves the omission and timer untouched", c do
    id = omit(c)
    i = Repo.one!(Incident)

    assert {:ok, _} =
             Monitoring.acknowledge(
               i.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => i.acknowledgement_revision,
                 "attention_revision" => i.attention_revision
               },
               "Checking",
               at()
             )

    assert {:error, :ineligible} = NotificationOmission.send_now(c.event, id, c.id)

    assert [["waiting", true, nil]] =
             rows("SELECT state,due_at IS NOT NULL,rescued_at FROM notification_omissions")

    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  test "rescue and a material change race for a single frozen action", c do
    id = omit(c, "silent")

    tasks = [
      Task.async(fn -> NotificationOmission.send_now(c.event, id, c.id) end),
      Task.async(fn ->
        Mondek.ChoiceSource.stage_choices(c.event, c.config.groups, 1, 1)
      end)
    ]

    [rescue_result, {:ok, _}] = Task.await_many(tasks)
    assert match?({:ok, [_]}, rescue_result) or rescue_result in [{:ok, :stale}, {:ok, :due}]
    assert [[1]] = rows("SELECT count(*) FROM notification_choice_sends")
    assert [[1]] = rows("SELECT count(*) FROM notification_selections")
  end
end
