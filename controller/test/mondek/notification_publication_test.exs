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
             NotificationProjectPreview.review(%{"manifest" => c.manifest}, "operator")

    preview.review_token
  end

  defp apply_review(c),
    do:
      NotificationPolicy.install(
        c.manifest,
        review(c),
        Mondek.NotificationPolicy.active_revision!(),
        "operator",
        live: true
      )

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
             NotificationPolicy.install(
               c.manifest,
               offline.review_token,
               Mondek.NotificationPolicy.active_revision!(),
               "operator",
               live: true
             )

    token = review(c)

    assert {:error, :stale_review} =
             NotificationPolicy.install(
               c.manifest,
               token,
               Mondek.NotificationPolicy.active_revision!(),
               "other",
               live: true
             )

    File.write!(c.path, Jason.encode!(%{c.profile | bearer_token: "other"}))

    assert {:error, :stale_review} =
             NotificationPolicy.install(
               c.manifest,
               token,
               Mondek.NotificationPolicy.active_revision!(),
               "operator",
               live: true
             )

    assert NotificationPublication.active() == nil
  end

  test "an installed OpenAI policy reserves the reviewed five seconds from eligibility", c do
    config =
      File.read!(c.path)
      |> Jason.decode!()
      |> Map.merge(%{
        "url" => Mondek.OpenAIDecisions.url(),
        "timeout_ms" => 5000,
        "openai_requirements" => %{"group" => %{"silent" => %{"health" => "WARN"}}},
        "openai_instructions" => "Use ordinary fallback."
      })

    File.write!(c.path, Jason.encode!(config))
    assert {:ok, 2} = apply_review(c)
    assert :ok = NotificationPublication.restore()
    assert {:ok, %{timeout_ms: 5000}} = NotificationPublication.configuration()
    stage()

    assert [[true]] =
             rows(
               "SELECT deadline = eligible + interval '5 seconds' FROM notification_selections"
             )

    [[id]] = rows("SELECT id FROM notification_selections")
    NotificationDispatch.run(id, :installed)

    assert [["fallback", "ineligible", nil, nil]] =
             rows("SELECT outcome,result,request_id,started_at FROM notification_selections")
  end

  test "a reviewed installed choice survives dispatcher restart and reaches only its approved loopback provider",
       c do
    preview = api("preview", %{manifest: c.manifest}, 200)
    assert preview["valid"]
    token = preview["review_token"]

    assert %{"review_token" => ^token} =
             api("preview", %{manifest: c.manifest, page: 2, review_token: token}, 200)

    assert %{"revision" => 2, "live" => true} =
             api("apply", %{manifest: c.manifest, revision: 1, review_token: token}, 200)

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
    assert NotificationPublication.work().provider == "unavailable"
    File.write!(c.path, Jason.encode!(%{c.profile | bearer_token: "changed"}))
    File.chmod!(c.path, 0o600)
    assert ^epoch = NotificationPublication.active()
    assert :unavailable = NotificationPublication.configuration()
    File.write!(c.path, Jason.encode!(c.profile))
    await_config()
    assert NotificationPublication.work().provider == "loaded"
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
    NotificationPublication.restore()
    assert {:ok, [_, _]} = NotificationQualification.stage(event)
    assert [] = rows("SELECT id FROM notification_selections")
  end

  test "a reviewed stop is actor-bound, cancels a call in flight and cannot be replayed", c do
    assert {:ok, 2} = apply_review(c)
    NotificationPublication.restore()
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
    NotificationPublication.restore()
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
      "transitions" => [["verified", "unavailable"], ["unavailable", "verified"]]
    }
  }
  defp context_setup(c) do
    now = DateTime.utc_now()

    names =
      if c[:many],
        do: Enum.map(1..12, &"source-#{&1}"),
        else: if(c[:shared], do: ~w(primary second), else: ~w(primary))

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
            required: !c[:optional],
            release_on: [["verified", "unavailable"]],
            mappings: %{
              Mondek.ContextEvidence.fingerprint(@schema) => %{
                key: "copy",
                values: %{"verified" => "verified", "unavailable" => "unavailable"}
              }
            }
          }
        }
    }

    manifest =
      if c[:mixed], do: put_in(manifest(), ["defaults", "warn"], "immediate"), else: manifest()

    File.write!(c.path, Jason.encode!(profile))
    assert {:ok, 2} = apply_review(%{c | manifest: manifest})
    NotificationPublication.restore()

    for item <- if(c[:many] || c[:mixed], do: assignments, else: [a]),
        do:
          sample(
            item,
            1,
            if(c[:mixed] && item != a, do: "WARN", else: "CRIT"),
            c[:initial] || "verified",
            now,
            100,
            c[:impacts] || []
          )

    [[event]] =
      if c[:shared],
        do: rows("SELECT event_id::text FROM notification_condition_heads"),
        else: rows("SELECT event_id::text FROM notification_decision_work")

    assert {:ok, _} = NotificationQualification.stage(event)
    [[id]] = rows("SELECT id FROM notification_selections")

    {event, id, if(c[:many], do: assignments, else: if(c[:shared], do: {a, hd(others)}, else: a)),
     now}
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
  test "material change during I/O fences the reply and falls back without another call", c do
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
    for _ <- 1..2, do: assert({:ok, _} = NotificationQualification.stage(event))
    refute_receive {:request, _, _, _}

    assert [[0, "fallback"]] =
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

    assert_released(id)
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
    NotificationPublication.restore()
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

  test "automatic startup resolves pending work without a file", c do
    key = "MONDEK_NOTIFICATION_DECISIONS_CONFIG"
    assert {:ok, 2} = apply_review(c)

    Task.async(fn ->
      NotificationPublication.restore()
      stage()
    end)
    |> Task.await()

    System.delete_env(key)
    binding = Application.fetch_env!(:mondek, :notification_generation)

    try do
      Application.put_env(:mondek, :notification_generation, {-1, nil})
      start_supervised!({NotificationDispatcher, source: :installed})
      refute_receive {:request, _, _, _}, 100
      assert [[nil]] = rows("SELECT outcome FROM notification_selections")
    after
      Application.put_env(:mondek, :notification_generation, binding)
    end

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             rows("SELECT outcome FROM notification_selections") == [["fallback"]]
           end)

    assert NotificationPublication.work().provider == "unavailable"
    refute_receive {:request, _, _, _}
  end

  test "a restarted controller does not disclose pending work to a changed private file", c do
    assert {:ok, 2} = apply_review(c)
    # The test owner exits with its private table, like a stopped controller.
    Task.async(fn ->
      NotificationPublication.restore()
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
    NotificationPublication.restore()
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
          NotificationPublication.restore()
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

    assert_released(id)
  end

  defp assert_released(id) do
    assert [[^id, 0, "silent"]] = rows("SELECT id,revision,outcome FROM notification_selections")
    assert [[^id, "a"]] = rows("SELECT selection_id,destination FROM notification_choice_sends")
    assert [["expired"]] = rows("SELECT state FROM notification_omissions")
  end

  @tag :empty_source_fixture
  @tag :optional
  test "optional evidence continues across generation reset only with the approved schema", c do
    {event, id, _, now} = context_setup(c)
    Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)
    [[stream]] = rows("SELECT stream_id::text FROM output_context_evidence")

    {:ok, [old]} =
      Repo.transaction(fn ->
        changes = Mondek.ContextEvidence.invalidate!([stream], now)
        Mondek.ContextReassessment.record!(changes, now)
        changes
      end)

    assert {:ok, _} = NotificationQualification.stage(event)
    assert [] == rows("SELECT FROM notification_choice_sends")

    # The first measurement of a fresh generation restarts the revision at one.
    for {generation, schema} <- [{2, "other"}, {3, old.schema_fingerprint}] do
      change = %{
        old
        | generation: generation,
          schema_fingerprint: schema,
          material_revision: 1,
          previous_value: nil,
          value: "unavailable",
          id: old.id + generation
      }

      Repo.transaction(fn -> Mondek.ContextReassessment.record!([change], now) end)
      assert {:ok, _} = NotificationQualification.stage(event)
      if generation == 2, do: assert([] == rows("SELECT FROM notification_choice_sends"))
    end

    assert_released(id)
  end

  @tag :empty_source_fixture
  @tag :optional
  test "optional expiry preserves the last known code for a later deterioration", c do
    {event, id, a, now} = context_setup(c)
    Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)
    assert {:ok, 1} = Mondek.ContextExpiry.tick(DateTime.add(now, 101))
    assert {:ok, _} = NotificationQualification.stage(event)
    assert [] == rows("SELECT FROM notification_choice_sends")

    assert [[%{"fields" => [%{"last_known" => "verified"}]}]] =
             rows("SELECT consumed FROM notification_choice_scopes")

    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 1), 200, [])
    assert [[%{"triggered" => [_]}]] = rows("SELECT consumed FROM notification_choice_scopes")
    assert {:ok, _} = NotificationQualification.stage(event)
    assert_released(id)
  end

  for action <- [:withdraw, :missing] do
    @tag :empty_source_fixture
    test "expiry releases locally after #{action} even if refreshed before staging", c do
      {event, id, a, now} = context_setup(c)

      assert {:ok, :ok} =
               Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

      if unquote(action) == :withdraw do
        {:ok, %{review_token: token}} = NotificationPublication.review_withdrawal("op")
        assert {:ok, _} = NotificationPublication.withdraw(token, "op")
      end

      File.rm!(c.path)
      NotificationPublication.restore()
      assert {:ok, _} = NotificationQualification.stage(event)
      assert [] == rows("SELECT FROM notification_choice_sends")
      assert {:ok, 1} = Mondek.ContextExpiry.tick(DateTime.add(now, 101))
      sample(a, 2, "CRIT", "verified", DateTime.add(now, 1), 200, [])
      for _ <- 1..2, do: assert({:ok, _} = NotificationQualification.stage(event))
      assert_released(id)
      refute_receive {:request, _, _, _}
    end
  end

  @tag :empty_source_fixture
  test "improvement does not page and a reviewed deterioration releases once", c do
    {event, id, a, now} = context_setup(Map.put(c, :initial, "unavailable"))

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(a, 2, "CRIT", "verified", DateTime.add(now, 1), 100, [])
    assert {:ok, _} = NotificationQualification.stage(event)
    assert [] == rows("SELECT FROM notification_choice_sends")
    sample(a, 3, "CRIT", "unavailable", DateTime.add(now, 2), 100, [])
    assert {:ok, _} = NotificationQualification.stage(event)
    assert_released(id)
  end

  @tag :empty_source_fixture
  @tag :shared
  test "an equivalent join during HTTP cannot force fallback or a second call", c do
    {_, id, {_, b}, now} = context_setup(c)
    worker = Task.async(fn -> NotificationDispatch.run(id, :installed) end)
    assert_receive {:request, pid, _, _}, 1000
    sample(b, 1, "CRIT", "verified", now, 100, [])
    [[head]] = rows("SELECT event_id::text FROM notification_condition_heads")
    assert {:ok, _} = NotificationQualification.stage(head)
    assert [[nil]] = rows("SELECT outcome FROM notification_selections")
    send(pid, {:reply, 1})
    Task.await(worker)
    assert [[0, "silent"]] = rows("SELECT revision,outcome FROM notification_selections")
    refute_receive {:request, _, _, _}
  end

  @tag :empty_source_fixture
  @tag :shared
  test "a later joiner cannot extend silence after the last original supporter recovers", c do
    {_, id, {a, b}, now} = context_setup(c)

    assert {:ok, :ok} =
             Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

    sample(b, 1, "CRIT", "verified", now, 100, [])
    [[head]] = rows("SELECT event_id::text FROM notification_condition_heads")
    assert {:ok, _} = NotificationQualification.stage(head)
    assert [] == rows("SELECT FROM notification_choice_sends")
    sample(a, 2, "OK", "verified", DateTime.add(now, 1), 100, [])
    [[head]] = rows("SELECT event_id::text FROM notification_condition_heads")
    assert {:ok, _} = NotificationQualification.stage(head)
    assert_released(id)
  end

  for index <- [0, 1] do
    @tag :empty_source_fixture
    @tag :shared
    @tag :mixed
    test "recovering mixed severity supporter #{index} leaves the other covered", c do
      {_, id, members, now} = context_setup(c)

      assert [[2]] =
               rows("SELECT jsonb_array_length(consumed->'pins') FROM notification_choice_scopes")

      Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)
      sample(elem(members, unquote(index)), 2, "OK", "verified", DateTime.add(now, 1), 100, [])
      [[head]] = rows("SELECT event_id::text FROM notification_condition_heads")
      assert {:ok, _} = NotificationQualification.stage(head)
      assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
      assert [] == rows("SELECT FROM notification_choice_sends")
    end
  end

  @tag :empty_source_fixture
  @tag :shared
  test "an old condition wake cannot release a narrowed impact", c do
    {old, id, {a, _}, now} =
      context_setup(Map.put(c, :impacts, [%{"key" => "blocked", "label" => "Blocked"}]))

    Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)
    sample(a, 2, "CRIT", "verified", DateTime.add(now, 1), 100, [])
    [[head]] = rows("SELECT event_id::text FROM notification_condition_heads")
    refute old == head
    for event <- [old, head], do: assert({:ok, _} = NotificationQualification.stage(event))
    assert [["waiting"]] = rows("SELECT state FROM notification_omissions")
    assert [] == rows("SELECT FROM notification_choice_sends")
  end

  @tag :empty_source_fixture
  @tag :shared
  @tag :many
  test "twelve rebooting services recover one by one without another request or page", c do
    {_, id, assignments, now} = context_setup(c)
    worker = Task.async(fn -> NotificationDispatch.run(id, :installed) end)
    assert_receive {:request, pid, _, _}, 1000
    send(pid, {:reply, 1})
    Task.await(worker)
    assert [["silent"]] = rows("SELECT outcome FROM notification_selections")

    for a <- assignments do
      sample(a, 2, "OK", "verified", DateTime.add(now, 1), 100, [])

      for [head] <- rows("SELECT event_id::text FROM notification_condition_heads"),
          do: assert({:ok, _} = NotificationQualification.stage(head))

      assert [] == rows("SELECT FROM notification_choice_sends")
    end

    assert [[1]] = rows("SELECT count(*) FROM notification_selections")
    refute_receive {:request, _, _, _}
  end

  @tag :empty_source_fixture
  test "replacement settles the withdrawn publication before a new observation can supersede it",
       c do
    impact = %{"key" => "blocked", "label" => "Blocked"}
    {_, _, a, now} = context_setup(Map.put(c, :impacts, [impact]))
    assert {:ok, 3} = apply_review(%{c | manifest: manifest()})
    NotificationPublication.restore()
    sample(a, 2, "CRIT", "unavailable", DateTime.add(now, 1), 100, [])

    [[event]] =
      rows("SELECT id::text FROM notification_events ORDER BY inserted_at DESC,id DESC LIMIT 1")

    assert {:ok, _} = NotificationQualification.stage(event)
    assert [["fallback", "removed"]] == rows("SELECT outcome,result FROM notification_selections")
  end

  test "reviewed HTTPS configuration restores without sending a request", c do
    File.write!(c.path, Jason.encode!(%{c.profile | url: "https://example.invalid/decide"}))
    assert {:ok, 2} = apply_review(c)
    NotificationPublication.restore()

    assert {:ok, %{url: "https://example.invalid/decide"}} =
             NotificationPublication.configuration()
  end
end
