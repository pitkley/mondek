# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPublicationTest do
  use Mondek.DataCase, async: false

  import Phoenix.ConnTest
  import Plug.Conn
  import OpenApiSpex.TestAssertions
  @endpoint MondekWeb.Endpoint

  alias Mondek.{
    ChoiceFixture,
    NotificationComparisonFixture,
    NotificationPolicy,
    NotificationDispatcher,
    NotificationDispatch,
    NotificationProjectPreview,
    NotificationPublication,
    NotificationQualification,
    NotificationFanout
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = ctx do
    NotificationFanout.configure(dir)
    unless ctx[:empty_source_fixture], do: connect()
    unless ctx[:empty_source_fixture], do: NotificationComparisonFixture.install!()
    {path, profile} = ChoiceFixture.private_provider(dir, 1500)
    %{path: path, profile: profile, manifest: if(!ctx[:empty_source_fixture], do: manifest())}
  end

  defp manifest do
    NotificationPolicy.snapshot!(1).manifest
    |> Map.put("version", 2)
    |> Map.put("choice_groups", [Map.put(ChoiceFixture.group(), "provider", "advisor")])
  end

  defp review(c) do
    assert {:ok, %{valid: true} = preview} =
             NotificationProjectPreview.review_install(c.manifest, "operator")

    preview.review_token
  end

  defp apply_review(c), do: NotificationPolicy.rehearse_install(c.manifest, review(c), "operator")
  defp rows(sql), do: Repo.query!(sql).rows

  defp await_config do
    assert Enum.any?(1..150, fn _ ->
             Process.sleep(10)
             match?({:ok, _}, NotificationPublication.configuration())
           end)
  end

  defp stage do
    assert disposition(ingest(measurement("CRIT"))) == "current"
    [[event]] = rows("SELECT event_id::text FROM notification_decision_work")
    assert {:ok, [_]} = NotificationQualification.stage(event)
    event
  end

  test "exclusive verification accepts live evidence but rejects rewritten generation rows", c do
    {:ok, %{valid: true}, plan} =
      NotificationProjectPreview.prepare_install(c.manifest, "operator")

    verify = fn ->
      mounted = NotificationProjectPreview.mounted_file()

      Mondek.NotificationActivation.exclusive(fn ->
        NotificationProjectPreview.verify_install!(plan.project, c.manifest, mounted, plan)
      end)
    end

    assert disposition(ingest(measurement("CRIT"))) == "current"
    assert {:ok, _} = verify.()
    assert Repo.query!("UPDATE configurations SET definition = definition").num_rows > 0
    assert {:error, :stale_review} = verify.()
    # Row versions are not part of the approval shown to an operator.
    {:ok, _, updated} = NotificationProjectPreview.prepare_install(c.manifest, "operator")
    assert updated.proof == plan.proof
    refute updated.boundary == plan.boundary
  end

  test "offline, wrong-actor and stale private approvals cannot activate a project", c do
    {:ok, offline} = NotificationProjectPreview.review(%{"manifest" => c.manifest})

    assert {:error, :stale_review} =
             NotificationPolicy.rehearse_install(c.manifest, offline.review_token, "operator")

    token = review(c)

    assert {:error, :stale_review} =
             NotificationPolicy.rehearse_install(c.manifest, token, "other")

    File.write!(c.path, Jason.encode!(%{c.profile | bearer_token: "other"}))

    assert {:error, :stale_review} =
             NotificationPolicy.rehearse_install(c.manifest, token, "operator")

    assert NotificationPublication.active() == nil
  end

  test "a reviewed installed choice survives dispatcher restart and reaches only its approved loopback provider",
       c do
    assert {:ok, 2} = apply_review(c)
    {id, 2, _} = NotificationPublication.active()
    start_supervised!({NotificationDispatcher, source: :installed})
    stop_supervised!(NotificationDispatcher)
    start_supervised!({NotificationDispatcher, source: :installed})
    assert ^id = NotificationDispatch.revision(:installed)
    await_config()
    stage()
    assert_receive {:request, pid, body, _}, 1500
    assert body["facts"] == %{"health" => "CRIT"}
    send(pid, {:reply, 1})

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             rows("SELECT outcome FROM notification_selections") == [["silent"]]
           end)

    refute_receive {:request, _, _, _}
  end

  test "a missing or rotated private file never takes over an existing epoch", c do
    assert {:ok, 2} = apply_review(c)
    epoch = NotificationPublication.active()
    File.rm!(c.path)
    start_supervised!({NotificationDispatcher, source: :installed})
    assert :unavailable = NotificationPublication.configuration()
    File.write!(c.path, Jason.encode!(%{c.profile | bearer_token: "changed"}))
    File.chmod!(c.path, 0o600)
    assert ^epoch = NotificationPublication.active()
    assert :unavailable = NotificationPublication.configuration()
    File.write!(c.path, Jason.encode!(c.profile))
    await_config()
    assert ^epoch = NotificationPublication.active()
    refute_receive {:request, _, _, _}
  end

  test "republishing identical credentials mints a fresh epoch and keeps grants prospective", c do
    assert {:ok, 2} = apply_review(c)
    assert disposition(ingest(measurement("CRIT"))) == "current"
    [[event]] = rows("SELECT event_id::text FROM notification_decision_work")
    {old, 2, _} = NotificationPublication.active()
    assert {:ok, 3} = apply_review(c)
    {new, 3, _} = NotificationPublication.active()
    refute new == old
    NotificationDispatch.recover(:installed)
    assert {:ok, [_, _]} = NotificationQualification.stage(event)
    assert [] = rows("SELECT id FROM notification_selections")
  end

  test "a reviewed stop is actor-bound, cancels a call in flight and cannot be replayed", c do
    assert {:ok, 2} = apply_review(c)
    NotificationDispatch.recover(:installed)
    stage()
    [[id]] = rows("SELECT id FROM notification_selections")
    worker = Task.async(fn -> NotificationDispatch.run(id, :installed) end)
    assert_receive {:request, pid, _, _}, 1000

    assert {:ok, %{work: %{started: 1}, review_token: token}} =
             NotificationPublication.review_withdrawal("op")

    assert {:error, :stale_review} = NotificationPublication.withdraw(token, "other")
    assert {:ok, %{revision: 2}} = NotificationPublication.withdraw(token, "op")
    send(pid, {:reply, 1})
    Task.await(worker)
    assert [["fallback", "removed"]] = rows("SELECT outcome,result FROM notification_selections")
    assert {:error, :stale_review} = NotificationPublication.withdraw(token, "op")
    assert nil == NotificationPublication.active()
    assert :unavailable == NotificationPublication.configuration()
  end

  test "a menu without exact approval leaves the ordinary route independent", c do
    assert {:ok, 2} = apply_review(c)
    NotificationDispatch.recover(:installed)
    rows("DELETE FROM notification_menu_approvals")
    assert disposition(ingest(measurement("CRIT"))) == "current"
    [[event]] = rows("SELECT event_id::text FROM notification_decision_work")
    assert {:ok, [_, _]} = NotificationQualification.stage(event)
    assert [] = rows("SELECT id FROM notification_selections")
  end

  alias Mondek.CoverageFixtures, as: F

  @schema %{
    "copy" => %{
      "values" => ~w(verified unavailable),
      "max_age_seconds" => 300,
      "transitions" => [["verified", "unavailable"]]
    }
  }
  defp context_setup(c) do
    now = DateTime.utc_now()

    names = if c[:shared], do: ~w(primary second), else: ~w(primary)

    checks =
      for name <- names do
        check =
          F.check(name)
          |> Map.put("freshness_seconds", 300)
          |> put_in(["outputs", Access.at(0), "context"], @schema)

        if c[:shared] do
          put_in(check, ["outputs", Access.at(0), "condition"], %{
            "namespace" => "backup",
            "key" => "copy",
            "label" => "Backup"
          })
        else
          check
        end
      end

    inventory =
      F.publication(
        [],
        Map.merge(Map.take(control(), ~w(installation_id session_id boot)), %{
          "source_id" => "controller-fixture-source",
          "checks" => checks
        })
      )
      |> Map.delete("coverage")

    assert {:ok, _} = Mondek.Inventory.reconcile(inventory, now, :context_v1)
    [a | others] = assignments = F.assignments(inventory)

    assert {:ok, _} =
             Monitoring.control(
               control(%{
                 "prepared" => Map.new(assignments, &{&1.id, 1}),
                 "features" => ["notification_context_v1"]
               }),
               now
             )

    NotificationComparisonFixture.install!()
    fields = ~w(menu health restore_point)

    profile = %{
      c.profile
      | inputs: fields,
        audiences: %{ops: fields},
        context: %{
          restore_point: %{
            required: false,
            mappings: %{
              Mondek.ContextEvidence.fingerprint(@schema) => %{
                key: "copy",
                values: %{"verified" => "verified", "unavailable" => "unavailable"}
              }
            }
          }
        }
    }

    {profile, manifest} =
      if c[:siblings] do
        role = %{
          recipient: "support",
          destination: "b",
          urgency: "immediate",
          role: "page_backup"
        }

        profile = %{
          profile
          | roles: [role | profile.roles],
            audiences: %{ops: fields, support: fields}
        }

        manifest =
          update_in(manifest(), ["choice_groups", Access.at(0)], fn group ->
            group
            |> Map.put("routes", ["ops-page", "support-page"])
            |> Map.update!("alternatives", fn options ->
              Enum.map(options, fn option ->
                [a] = option["omissions"]

                sibling = if c[:ambiguous], do: hd(hd(options)["omissions"]), else: a

                Map.put(option, "omissions", [
                  a,
                  %{sibling | "recipient" => "support", "destination" => "b"}
                ])
              end)
            end)
          end)

        {profile, manifest}
      else
        {profile, manifest()}
      end

    File.write!(c.path, Jason.encode!(profile))
    assert {:ok, 2} = apply_review(%{c | manifest: manifest})
    NotificationDispatch.recover(:installed)
    sample(a, 1, "CRIT", "verified", now, 100, c[:impacts] || [])
    [[event]] = rows("SELECT event_id::text FROM notification_decision_work")
    assert {:ok, _} = NotificationQualification.stage(event)
    [[id]] = rows("SELECT id FROM notification_selections")
    {event, id, if(c[:shared], do: {a, hd(others)}, else: a), now}
  end

  defp sample(a, seq, health, value, now, seconds, impacts) do
    time = Monitoring.iso(now)
    entry = %{"value" => value, "valid_until" => Monitoring.iso(DateTime.add(now, seconds))}

    report =
      measurement(health, seq, %{
        "assignment_id" => a.id,
        "generation" => a.desired_generation,
        "started_at" => time,
        "evaluated_at" => time
      })
      |> update_in(
        ["results", Access.at(0)],
        &Map.merge(&1, %{
          "key" => "health",
          "source_at" => time,
          "context" => %{"copy" => entry},
          "impacts" => impacts
        })
      )

    assert disposition(Monitoring.ingest(envelope([report]), now, :context_v1)) == "current"
  end

  @tag :empty_source_fixture
  test "material change during I/O wakes staging and supersedes only once", c do
    {event, id, a, now} = context_setup(c)
    worker = Task.async(fn -> NotificationDispatch.run(id, :installed) end)
    assert_receive {:request, pid, body, _}, 1000
    assert body["facts"]["restore_point"] == "verified"
    [[before]] = rows("SELECT staging_version FROM notification_decision_work")
    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 1), 100, [])
    [[after_change]] = rows("SELECT staging_version FROM notification_decision_work")
    assert after_change > before
    send(pid, {:reply, 1})
    Task.await(worker)
    assert [[nil]] = rows("SELECT outcome FROM notification_selections")
    for _ <- 1..2, do: assert({:ok, _} = NotificationQualification.stage(event))

    assert [[0, "superseded"], [1, nil]] =
             rows("SELECT revision,outcome FROM notification_selections ORDER BY revision")
  end

  @tag :empty_source_fixture
  test "expiry wakes an untimed omission without extending evidence", c do
    {event, id, _, now} = context_setup(c)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    [[before]] = rows("SELECT staging_version FROM notification_decision_work")
    assert {:ok, 1} = Mondek.ContextExpiry.tick(DateTime.add(now, 101))
    [[after_change]] = rows("SELECT staging_version FROM notification_decision_work")
    assert after_change > before
    assert {:ok, _} = NotificationQualification.stage(event)

    assert [[0, "silent"], [1, nil]] =
             rows("SELECT revision,outcome FROM notification_selections ORDER BY revision")
  end

  defp api(action, params, status) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/" <> action, Jason.encode!(params))

    body = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "private-token"
    refute conn.resp_body =~ "127.0.0.1"
    body
  end

  test "operator can withdraw without the file and review pending work", c do
    assert {:ok, 2} = apply_review(c)
    NotificationDispatch.recover(:installed)
    stage()
    File.rm!(c.path)

    %{"review_token" => token, "work" => %{"pending" => 1}} =
      api("review-provider-withdrawal", %{}, 200)

    assert %{"revision" => 2} = api("withdraw-provider", %{"review_token" => token}, 200)
    api("withdraw-provider", %{"review_token" => token}, 409)
    api("review-provider-withdrawal", %{}, 409)

    assert [[true]] =
             rows(
               "SELECT withdrawn_at IS NOT NULL AND withdrawn_by IS NOT NULL FROM notification_provider_publications"
             )
  end

  test "a running dispatcher adopts only the reviewed replacement epoch", c do
    assert {:ok, 2} = apply_review(c)
    start_supervised!({NotificationDispatcher, source: :installed})
    await_config()
    assert {:ok, 3} = apply_review(c)
    await_config()
    assert {:ok, %{revision: 3}} = NotificationPublication.configuration()
    stage()
    assert_receive {:request, pid, _, _}, 1000
    send(pid, {:reply, 1})
  end

  test "a restarted controller does not disclose pending work to a changed private file", c do
    assert {:ok, 2} = apply_review(c)
    # The test owner exits with its private table, like a stopped controller.
    Task.async(fn ->
      NotificationDispatch.recover(:installed)
      stage()
    end)
    |> Task.await()

    File.write!(c.path, Jason.encode!(%{c.profile | bearer_token: "changed"}))
    start_supervised!({NotificationDispatcher, source: :installed})

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)

             rows("SELECT outcome,result FROM notification_selections") == [
               ["fallback", "unavailable"]
             ]
           end)

    assert {_, 2, _} = NotificationPublication.active()
    refute_receive {:request, _, _, _}
  end

  @tag capture_log: true
  test "dispatch lane crash bursts leave the omission and deadline lanes intact", c do
    assert {:ok, 2} = apply_review(c)
    root = start_supervised!({NotificationDispatcher, source: :installed})
    await_config()
    lanes = Map.new(Supervisor.which_children(root), fn {name, pid, _, _} -> {name, pid} end)

    child = fn lane ->
      [{_, pid, _, _}] = Supervisor.which_children(lanes[lane])
      pid
    end

    deadline = child.(:deadline)
    omission = child.(:omission)

    for _ <- 1..5 do
      pid = child.(:dispatch)
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(5)
               is_pid(child.(:dispatch)) and child.(:dispatch) != pid
             end)
    end

    assert deadline == child.(:deadline)
    assert omission == child.(:omission)
    await_config()
  end

  test "an acknowledgement cycle during a call fences its reply without spending a material revision",
       c do
    assert {:ok, 2} = apply_review(c)
    NotificationDispatch.recover(:installed)
    stage()
    [[id]] = rows("SELECT id FROM notification_selections")
    worker = Task.async(fn -> NotificationDispatch.run(id, :installed) end)
    assert_receive {:request, pid, _, _}, 1000

    for mode <- ["until_incident_ends", "end"] do
      i = Repo.one!(Incident)

      assert {:ok, _} =
               Monitoring.acknowledge(
                 i.id,
                 %{
                   "mode" => mode,
                   "revision" => i.acknowledgement_revision,
                   "attention_revision" => i.attention_revision
                 },
                 "Checking",
                 at()
               )
    end

    send(pid, {:reply, 1})
    Task.await(worker)

    assert [[0, "fallback", "changed"]] =
             rows("SELECT revision,outcome,result FROM notification_selections")
  end

  @tag :empty_source_fixture
  test "a refresh and an unrelated denial do not consume a material revision", c do
    {event, id, a, now} = context_setup(c)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(a, 2, "CRIT", "verified", DateTime.add(now, 1), 120, [])

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "support", "*", "op")

    assert {:ok, _} = NotificationQualification.stage(event)
    assert [[0, "silent"]] = rows("SELECT revision,outcome FROM notification_selections")
  end

  @tag :empty_source_fixture
  test "narrowing observations inherit silence and a later material wake uses the latest event",
       c do
    impacts = for i <- 1..3, do: %{"key" => "impact-#{i}", "label" => "Impact #{i}"}
    {_, id, a, now} = context_setup(Map.put(c, :impacts, impacts))

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    original = File.read!(c.path)

    latest =
      for seq <- 2..4 do
        if seq in [2, 3] do
          File.write!(c.path, if(seq == 2, do: Jason.encode!(c.profile), else: original))
          revision = seq + 1
          assert {:ok, ^revision} = apply_review(%{c | manifest: manifest()})
          NotificationDispatch.recover(:installed)
        end

        sample(
          a,
          seq,
          "CRIT",
          "verified",
          DateTime.add(now, seq * 100, :millisecond),
          100,
          Enum.take(impacts, 4 - seq)
        )

        [[event]] =
          rows(
            "SELECT id::text FROM notification_events ORDER BY inserted_at DESC,id DESC LIMIT 1"
          )

        assert {:ok, _} = NotificationQualification.stage(event)
        event
      end

    assert length(Enum.uniq(latest)) == 3
    assert [[0, "silent"]] == rows("SELECT revision,outcome FROM notification_selections")
    event = List.last(latest)
    query = "SELECT staging_version FROM notification_decision_work WHERE event_id='#{event}'"
    [[before]] = rows(query)
    sample(a, 5, "CRIT", "unavailable", DateTime.add(now, 500, :millisecond), 100, [])
    [[after_change]] = rows(query)
    assert after_change > before
    assert {:ok, _} = NotificationQualification.stage(event)

    assert [[1, nil]] ==
             rows("SELECT revision,outcome FROM notification_selections WHERE revision=1")
  end

  @tag :empty_source_fixture
  test "a pre-start narrowing preserves the earlier omission", c do
    impacts = [%{"key" => "blocked", "label" => "Blocked"}]
    {event, id, a, now} = context_setup(Map.put(c, :impacts, impacts))

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 100, :millisecond), 100, impacts)
    assert {:ok, _} = NotificationQualification.stage(event)
    [[next]] = rows("SELECT id FROM notification_selections WHERE revision=1")
    sample(a, 3, "CRIT", "unavailable", DateTime.add(now, 200, :millisecond), 100, [])

    [[latest]] =
      rows("SELECT id::text FROM notification_events ORDER BY inserted_at DESC,id DESC LIMIT 1")

    assert {:ok, _} = NotificationQualification.stage(latest)
    NotificationDispatch.run(next, :installed)
    assert [["changed"]] = rows("SELECT result FROM notification_selections WHERE revision=1")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT destination FROM notification_choice_sends")
    refute_receive {:request, _, _, _}
  end

  @tag :empty_source_fixture
  test "a failed request racing a control change preserves prior silence", c do
    {event, id, a, now} = context_setup(c)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 100, :millisecond), 100, [])
    assert {:ok, _} = NotificationQualification.stage(event)
    [[next]] = rows("SELECT id FROM notification_selections WHERE revision=1")
    worker = Task.async(fn -> NotificationDispatch.run(next, :installed) end)
    assert_receive {:request, pid, _, _}, 1000

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(Ecto.UUID.generate(), "ops", "*", "op")

    [[request]] = rows("SELECT request_id::text FROM notification_selections WHERE revision=1")
    NotificationDispatch.release(next, "unavailable", request)
    send(pid, {:reply, 1})
    Task.await(worker)
    assert [["changed"]] == rows("SELECT result FROM notification_selections WHERE revision=1")
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT destination FROM notification_choice_sends")
  end

  @tag :empty_source_fixture
  @tag :shared
  test "a later condition contributor wakes its own reassessed silence", c do
    {_, id, {a, b}, now} = context_setup(c)

    head = fn ->
      [[event]] = rows("SELECT event_id::text FROM notification_condition_heads")
      event
    end

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(b, 1, "CRIT", "verified", now, 100, [])
    assert {:ok, _} = NotificationQualification.stage(head.())
    assert [[0]] == rows("SELECT revision FROM notification_selections")
    sample(a, 2, "OK", "verified", now, 100, [])
    event = head.()
    assert {:ok, _} = NotificationQualification.stage(event)
    [[next]] = rows("SELECT id FROM notification_selections WHERE revision=1")

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(next, "silent") end)

    query = "SELECT staging_version FROM notification_decision_work WHERE event_id='#{event}'"
    [[before]] = rows(query)
    sample(b, 2, "CRIT", "unavailable", DateTime.add(now, 100, :millisecond), 100, [])
    [[after_change]] = rows(query)
    assert after_change > before
    assert {:ok, _} = NotificationQualification.stage(event)

    assert [[2, nil]] ==
             rows("SELECT revision,outcome FROM notification_selections WHERE revision=2")
  end

  @tag :empty_source_fixture
  @tag :siblings
  @tag :ambiguous
  test "an indistinguishable reduction retains the remaining silence", c do
    {event, id, a, now} = context_setup(c)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "later") end)

    [[omission]] = rows("SELECT id FROM notification_omissions WHERE destination='a'")
    rows("UPDATE notification_omissions SET due_at=now() WHERE destination='a'")
    Mondek.NotificationOmission.expire(omission)
    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 500, :millisecond), 100, [])
    assert {:ok, _} = NotificationQualification.stage(event)
    assert [[0, "later"]] == rows("SELECT revision,outcome FROM notification_selections")
    assert [["a"]] == rows("SELECT destination FROM notification_choice_sends")

    assert [["waiting", nil]] ==
             rows("SELECT state,due_at FROM notification_omissions WHERE destination='b'")
  end

  for action <- [:expire, :rescue] do
    @tag :empty_source_fixture
    @tag :siblings
    test "reassess only the approved sibling after #{action}", c do
      {event, id, a, now} = context_setup(c)
      option = if unquote(action) == :expire, do: "later", else: "silent"

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, option) end)

      [[omission]] = rows("SELECT id FROM notification_omissions WHERE destination='a'")

      if unquote(action) == :expire do
        rows("UPDATE notification_omissions SET due_at=now() WHERE destination='a'")
        Mondek.NotificationOmission.expire(omission)
      else
        assert {:ok, [_]} = Mondek.NotificationOmission.send_now(event, omission, id)
      end

      assert [["a"]] == rows("SELECT destination FROM notification_choice_sends")
      sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 1), 100, [])
      assert {:ok, _} = NotificationQualification.stage(event)
      [[next]] = rows("SELECT id FROM notification_selections WHERE revision=1")
      worker = Task.async(fn -> NotificationDispatch.run(next, :installed) end)
      assert_receive {:request, pid, body, _}, 1000
      assert Jason.encode!(body) =~ "page_backup"
      refute Jason.encode!(body) =~ "page_owner"
      send(pid, {:reply, 1})
      Task.await(worker)
      assert [["silent"]] == rows("SELECT outcome FROM notification_selections WHERE revision=1")
    end
  end

  @tag :empty_source_fixture
  test "replacement settles the withdrawn publication before a new observation can supersede it",
       c do
    impact = %{"key" => "blocked", "label" => "Blocked"}
    {_, _, a, now} = context_setup(Map.put(c, :impacts, [impact]))
    assert {:ok, 3} = apply_review(%{c | manifest: manifest()})
    NotificationDispatch.recover(:installed)
    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 1), 100, [])

    [[event]] =
      rows("SELECT id::text FROM notification_events ORDER BY inserted_at DESC,id DESC LIMIT 1")

    assert {:ok, _} = NotificationQualification.stage(event)
    assert [["fallback", "removed"]] == rows("SELECT outcome,result FROM notification_selections")
  end

  test "external HTTPS is previewable but refused by the rehearsal installer", c do
    File.write!(c.path, Jason.encode!(%{c.profile | url: "https://example.invalid/decide"}))
    assert {:error, :stale_review} = apply_review(c)
    assert is_nil(NotificationPublication.active())
  end
end
