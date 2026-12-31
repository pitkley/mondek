# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationOmissionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    ChoiceFixture,
    NotificationDispatch,
    NotificationOmission,
    NotificationQualification,
    NotificationSelection,
    NotificationStagingWorker
  }

  @moduletag :tmp_dir

  setup c do
    if c[:siblings],
      do: ChoiceFixture.setup_choice(c.tmp_dir),
      else: ChoiceFixture.dispatch(c.tmp_dir)
  end

  defp rows(sql), do: Repo.query!(sql).rows
  defp choose(id, vote), do: Repo.transaction(fn -> NotificationSelection.choose!(id, vote) end)

  defp omit(c, vote \\ "later") do
    assert {:ok, :ok} = choose(c.id, vote)
    [[id]] = rows("SELECT id FROM notification_omissions")
    id
  end

  defp reassess(c, material) do
    assert {:ok, [_]} =
             NotificationStagingWorker.stage_choices(c.event, c.config.groups, material, 1)

    [[id]] = rows("SELECT id FROM notification_selections WHERE outcome IS NULL")
    NotificationDispatch.publish(c.source, %{c.config | material: material})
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

  test "shortening an existing omission takes no new quota", c do
    omit(c, "silent")
    next = reassess(c, 1)
    fill(63, 0, "waiting")
    assert {:ok, :ok} = choose(next, "later")
    assert [[1]] = rows("SELECT count(*) FROM notification_omissions WHERE due_at IS NOT NULL")
    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  test "provider withdrawal survives a deadline scan and a subsequent restart", c do
    omit(c)
    next = reassess(c, 1)
    NotificationDispatch.publish(c.source, nil)
    NotificationDispatch.publish(c.source, c.config)
    assert {:ok, :ok} = NotificationDispatch.release(next, "timeout", :due)
    assert [["removed"]] = rows("SELECT result FROM notification_selections WHERE revision=1")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  test "a new material change before the withdrawal wake starts the next reassessment", c do
    omit(c, "silent")

    for material <- [1, 2] do
      NotificationDispatch.publish(c.source, %{c.config | material: material})
      version = NotificationDispatch.revision(c.source)
      assert {:ok, [_]} = NotificationDispatch.stage(c.event, c.source, version)

      assert [[^material, ^version]] =
               rows(
                 "SELECT revision,provider_revision FROM notification_selections WHERE outcome IS NULL"
               )
    end

    assert [["removed"]] = rows("SELECT result FROM notification_selections WHERE revision=1")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  for change <- [:replace, :missing] do
    test "an obsolete queued reassessment preserves existing silence on #{change}", c do
      omit(c, "silent")
      NotificationDispatch.publish(c.source, %{c.config | material: 1})
      version = NotificationDispatch.revision(c.source)
      assert {:ok, [_]} = NotificationDispatch.stage(c.event, c.source, version)

      [[next, ^version]] =
        rows("SELECT id,provider_revision FROM notification_selections WHERE outcome IS NULL")

      case unquote(change) do
        :replace ->
          NotificationDispatch.publish(c.source, c.config)

        :missing ->
          rows(
            "UPDATE notification_selections SET deadline=clock_timestamp() WHERE outcome IS NULL"
          )

          NotificationDispatch.recover(nil)
      end

      assert {:ok, :ok} = NotificationDispatch.release(next, "timeout", :due)
      assert [["removed"]] = rows("SELECT result FROM notification_selections WHERE revision=1")
      assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
      assert [] = rows("SELECT FROM notification_choice_sends")
    end
  end

  test "a provider outage during reassessment still applies fallback", c do
    omit(c)
    next = reassess(c, 1)
    task = Task.async(fn -> NotificationDispatch.run(next, c.source) end)
    assert_receive {:request, pid, _, _}, 1000
    send(pid, :outage)
    Task.await(task)
    assert [[^next]] = rows("SELECT selection_id FROM notification_choice_sends")
    assert [["settled"]] = rows("SELECT state FROM notification_omissions")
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

  defp sibling_group do
    ChoiceFixture.group()
    |> Map.put("routes", ["ops-page", "support-page"])
    |> Map.update!("alternatives", fn options ->
      Enum.map(options, fn option ->
        [a] = option["omissions"]

        Map.put(option, "omissions", [
          a,
          %{a | "recipient" => "support", "destination" => "b"}
        ])
      end)
    end)
  end

  @tag :siblings
  test "withdrawal and a due sibling leave the remaining reassessment time to decide", c do
    group = sibling_group()
    assert {:ok, []} = NotificationStagingWorker.stage_choices(c.event, [group], 0, 1)
    [[generation]] = rows("SELECT id FROM notification_selections")
    assert {:ok, :ok} = choose(generation, "later")
    assert {:ok, []} = NotificationStagingWorker.stage_choices(c.event, [group], 1, 1)
    NotificationDispatch.publish(NotificationDispatch.new_source(), nil)
    rows("UPDATE notification_omissions SET due_at=now() WHERE destination='b'")

    rows(
      "UPDATE notification_choice_scopes SET ceiling=(SELECT min(due_at) FROM notification_omissions)"
    )

    assert {:ok, _} = NotificationStagingWorker.stage_choices(c.event, [group], 2, 1)

    assert [[2, nil]] =
             rows("SELECT revision,outcome FROM notification_selections WHERE revision=2")

    assert [["b"]] = rows("SELECT destination FROM notification_choice_sends")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions WHERE destination='a'")
  end

  @tag :siblings
  test "a due sibling does not swallow the requested rescue", c do
    assert {:ok, []} = NotificationStagingWorker.stage_choices(c.event, [sibling_group()], 0, 1)
    [[generation]] = rows("SELECT id FROM notification_selections")
    assert {:ok, :ok} = choose(generation, "later")
    rows("UPDATE notification_omissions SET due_at=now() WHERE destination='b'")
    [[id]] = rows("SELECT id FROM notification_omissions WHERE destination='a'")
    assert {:ok, [page]} = NotificationOmission.send_now(c.event, id, generation)
    assert page.destination == "webhook:a"

    assert [["a", true], ["b", false]] =
             rows(
               "SELECT destination,rescued_at IS NOT NULL FROM notification_omissions ORDER BY destination"
             )

    assert [[2]] = rows("SELECT count(*) FROM notification_choice_sends")
  end

  test "rescue after withdrawal still reserves an untimed page", c do
    id = omit(c, "silent")
    next = reassess(c, 1)
    NotificationDispatch.publish(c.source, nil)
    assert {:ok, [page]} = NotificationOmission.send_now(c.event, id, next)
    assert page.destination == "webhook:a"
    assert [[true]] = rows("SELECT rescued_at IS NOT NULL FROM notification_omissions")
  end

  for revision <- [1, 3] do
    @tag :siblings
    test "rescue at revision #{revision} preserves the sibling deadline", c do
      group = sibling_group()

      stage = fn material ->
        assert {:ok, []} = NotificationStagingWorker.stage_choices(c.event, [group], material, 1)
        [[id]] = rows("SELECT id FROM notification_selections WHERE outcome IS NULL")
        id
      end

      assert {:ok, :ok} = choose(stage.(0), "later")

      [[id, due], [_other, due]] =
        rows("SELECT id,due_at FROM notification_omissions ORDER BY destination")

      next = Enum.reduce(1..unquote(revision), nil, fn n, _ -> stage.(n) end)
      assert {:ok, [page]} = NotificationOmission.send_now(c.event, id, next)
      assert page.destination == "webhook:a"
      assert {:ok, :stale} = choose(next, "silent")

      assert [[^due, "waiting"]] =
               rows("SELECT due_at,state FROM notification_omissions WHERE destination='b'")

      assert {:ok, [^page]} =
               NotificationStagingWorker.stage_choices(c.event, [group], unquote(revision), 1)

      assert [["a"]] = rows("SELECT destination FROM notification_choice_sends")
    end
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

  test "withdrawal sees a reassessment reserved in a concurrent transaction", c do
    omit(c)
    NotificationDispatch.publish(c.source, %{c.config | material: 1})
    version = NotificationDispatch.revision(c.source)
    parent = self()

    writer =
      Task.async(fn ->
        Repo.transaction(fn ->
          assert {:ok, [_]} =
                   NotificationDispatch.stage(c.event, c.source, version)

          send(parent, :reserved)
          # Wait until withdrawal is blocked on this transaction.
          assert Enum.any?(1..100, fn _ ->
                   Process.sleep(5)

                   rows(
                     "SELECT 1 FROM pg_locks WHERE locktype='advisory' AND objid=774032 AND NOT granted"
                   ) != []
                 end)
        end)
      end)

    assert_receive :reserved, 1000
    NotificationDispatch.publish(c.source, nil)
    Task.await(writer)

    [[next, "removed"]] =
      rows("SELECT id,result FROM notification_selections WHERE outcome IS NULL")

    assert {:ok, :ok} = NotificationDispatch.release(next, "timeout", :due)
    assert [] == rows("SELECT FROM notification_choice_sends")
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

  for action <- [:rescue, :remove] do
    test "#{action} fences the HTTP reply during reassessment", c do
      id = omit(c)
      next = reassess(c, 1)
      task = Task.async(fn -> NotificationDispatch.run(next, c.source) end)
      assert_receive {:request, pid, _, _}, 1000
      assert {:ok, :stale} = NotificationOmission.send_now(c.event, id, c.id)
      intervene(unquote(action), c, id, next)
      send(pid, {:reply, 1})
      Task.await(task)
      verify(unquote(action), c)
    end
  end

  defp intervene(:remove, c, _, _), do: NotificationDispatch.publish(c.source, nil)

  defp intervene(:rescue, c, id, next) do
    assert {:ok, [page]} = NotificationOmission.send_now(c.event, id, next)
    assert page.projection["choice_id"] == c.id
  end

  defp verify(:remove, c) do
    assert [["waiting", true]] =
             rows("SELECT state,due_at IS NOT NULL FROM notification_omissions")

    assert [] == rows("SELECT FROM notification_choice_sends")
    assert {:ok, [_]} = NotificationQualification.stage(c.event)
    assert is_integer(reassess(c, 2))
  end

  defp verify(:rescue, c) do
    assert [[1]] = rows("SELECT count(*) FROM notification_choice_sends")
    assert {:ok, [page, _]} = NotificationQualification.stage(c.event)
    assert page.projection["choice_id"] == c.id
  end
end
