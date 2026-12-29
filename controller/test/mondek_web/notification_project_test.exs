# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationProjectTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  import OpenApiSpex.TestAssertions
  alias Mondek.{NotificationFanout, NotificationObligation, ResultStream}
  @endpoint MondekWeb.Endpoint
  @path "/api/v1/notification-project/preview"
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir, "https://example.invalid/never-expose")
    :ok
  end

  defp manifest do
    runner = control()["installation_id"]

    %{
      "version" => 1,
      "defaults" => %{"warn" => "routine", "crit" => "immediate"},
      "recipients" => [
        %{"id" => "ops", "destinations" => ~w(a b c), "fallback" => "a", "interrupting" => ["b"]}
      ],
      "operator" => %{"recipient" => "ops", "destination" => "c"},
      "mappings" => [
        %{
          "id" => "checks",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "loss",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "page",
          "priority" => 10,
          "recipient" => "ops",
          "match" => %{"kind" => "health", "urgency" => "immediate"},
          "destinations" => ["b", "b"],
          "protected" => true
        }
      ]
    }
  end

  defp request(project, extra \\ %{}, status \\ 200) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post(@path, Jason.encode!(Map.put(extra, "manifest", project)))

    result = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "never-expose"
    refute conn.resp_body =~ "private-label"
    result
  end

  defp command(action, body, status \\ 200) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/notification-project/" <> action, Jason.encode!(body))

    result = json_response(conn, status)
    assert_operation_response(conn)
    refute conn.resp_body =~ "never-expose"
    result
  end

  test "reviewed HTTP apply opts into and removes Routine grouping" do
    Mondek.NotificationPolicyFixture.reset!()
    budget = Application.get_env(:mondek, :notification_max_attempts, 100)

    on_exit(fn ->
      Application.put_env(:mondek, :notification_max_attempts, budget)
      Mondek.NotificationTransactions.reserve(false)
      Mondek.NotificationPolicyFixture.reset!()
    end)

    connect()

    route = %{
      "id" => "services",
      "recipient" => "ops",
      "priority" => 1,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "destinations" => ["a"],
      "batch" => %{}
    }

    Repo.update_all(ResultStream, set: [environment: "prod"])
    target = hd(Repo.all(ResultStream)).target

    host = %{
      "environment" => "prod",
      "target_kind" => target["kind"],
      "target_key" => target["key"],
      "host" => "web"
    }

    project = manifest() |> Map.update!("routes", &[route | &1]) |> Map.put("batch_hosts", [host])
    preview = request(project)
    assert preview["batching"]["live_apply"]
    assert preview["transitions"]["timing"] =~ "wait for collection"

    apply = %{
      manifest: project,
      revision: preview["revision"],
      review_token: preview["review_token"]
    }

    Application.put_env(:mondek, :notification_max_attempts, 1)
    command("apply", apply, 409)

    assert Enum.any?(request(project)["rows"], fn row ->
             Enum.any?(
               row["actions"],
               &(get_in(&1, ["batch", "paths", "a", "bypass"]) == "insufficient_attempt_budget")
             )
           end)

    Application.put_env(:mondek, :notification_max_attempts, budget)
    assert %{"revision" => 1, "live" => true} = command("apply", apply)

    assert %{"revision" => 2, "live" => true} =
             command("apply", %{
               manifest: manifest(),
               revision: 1,
               review_token: request(manifest())["review_token"]
             })

    refute request(manifest())["batching"]
  end

  test "activation requires review, denial persists separately and removal is reviewed" do
    Mondek.NotificationPolicyFixture.reset!()

    on_exit(fn ->
      Mondek.NotificationTransactions.reserve(false)
      Mondek.NotificationPolicyFixture.reset!()
    end)

    connect()
    project = manifest()
    preview = request(project)
    assert preview["capacity"]["reserve"] == ["b"]
    refute preview["live"]

    apply = %{
      manifest: project,
      revision: preview["revision"],
      review_token: preview["review_token"]
    }

    denial = %{recipient: "ops", scope: "*", request_id: Ecto.UUID.generate()}
    assert command("deny", denial, 409)["error"]["code"] == "inactive_route"
    assert command("review-removal", %{}, 409)["error"]["code"] == "inactive_route"
    command("apply", %{apply | review_token: "invalid"}, 409)
    refute Mondek.NotificationPolicy.ever_live?()
    assert %{"revision" => 1, "live" => true} = command("apply", apply)
    command("apply", apply, 409)
    assert request(project)["live"]
    id = Ecto.UUID.generate()

    assert %{"status" => "pending"} =
             command("deny", %{recipient: "ops", scope: "*", request_id: id})

    review = command("review-removal", %{})
    assert review["disclosure"] == "all_installation_scopes"
    assert review["drainers"] == ["c"]
    command("remove", Map.take(review, ~w(review_token revision)), 409)
    restore = command("review-restore", %{id: id})

    assert %{"status" => "cancelled"} =
             command("restore", %{id: id, review_token: restore["review_token"]})

    review = command("review-removal", %{})

    assert %{"revision" => 2, "live" => false} =
             command("remove", Map.take(review, ~w(review_token revision)))
  end

  defp snapshot do
    for table <- [
          Occurrence,
          NotificationObligation,
          Oban.Job,
          Incident,
          Assignment,
          ResultStream,
          Mondek.NotificationTests
        ] do
      Repo.all(from row in table, order_by: row.id)
    end
  end

  test "review uses running file and real scopes, preserves gates and creates no work" do
    connect()
    ingest(measurement("CRIT"))
    incident = Repo.one!(Incident)

    assert {:ok, _} =
             Monitoring.acknowledge(
               incident.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => incident.acknowledgement_revision,
                 "attention_revision" => incident.attention_revision
               },
               "private-label",
               at()
             )

    before = snapshot()
    preview = request(manifest())
    assert preview["valid"]
    assert preview["status"] =~ "not active"
    assert preview["total"] == 4
    assert preview["file_active"] == ["a", "b"]
    assert preview["proposed_selection"] == ~w(a b c)
    assert preview["operator_notice"]["sent"] == false
    assert Enum.any?(preview["existing_work"]["items"], &("acknowledgement" in &1["gates"]))
    active = Enum.find(preview["rows"], & &1["open"])
    assert active["open"]["incident_id"] == incident.id

    assert [
             %{"destinations" => ["a"]},
             %{"destinations" => ["b"], "protected" => true, "exact_case_eligible" => false}
           ] = active["actions"]

    assert request(manifest(), %{"review_token" => preview["review_token"], "page" => 2})["rows"] ==
             []

    assert snapshot() == before
  end

  test "live incidents, impacts, acknowledgement, closure and parameter edits preserve review" do
    connect()
    project = manifest()
    preview = request(project)
    paging = %{"review_token" => preview["review_token"]}
    result = measurement("CRIT")

    report =
      update_in(
        result,
        ["results", Access.at(0)],
        &Map.put(&1, "impacts", [%{"key" => "risk", "label" => "private-label"}])
      )

    ingest(report)
    incident = Repo.one!(Incident)

    assert Enum.any?(request(project, paging)["rows"], fn row ->
             row["open"] && Enum.any?(row["actions"], &(&1["impact_key"] == "risk"))
           end)

    assert {:ok, _} =
             Monitoring.acknowledge(
               incident.id,
               %{
                 "mode" => "until_incident_ends",
                 "revision" => incident.acknowledgement_revision,
                 "attention_revision" => incident.attention_revision
               },
               "operator",
               at()
             )

    assert Enum.any?(
             request(project, paging)["existing_work"]["items"],
             &("acknowledgement" in &1["gates"])
           )

    ingest(measurement("OK", 2))
    refute Enum.any?(request(project, paging)["rows"], & &1["open"])
    Repo.update_all(Assignment, inc: [desired_generation: 1])
    assert request(project, paging)["valid"]
    Repo.update_all(ResultStream, set: [environment: "production"])
    request(project, paging, 409)
    Repo.update_all(ResultStream, set: [retired_at: at()])
    empty = request(project)
    Repo.update_all(ResultStream, set: [retired_at: nil])
    request(project, %{"review_token" => empty["review_token"]}, 409)
  end

  test "assignments without active outputs never introduce a runner loss scope" do
    Repo.update_all(ResultStream, set: [retired_at: at()])
    Repo.update_all(Assignment, set: [runner_id: nil])
    preview = request(manifest())
    assert preview["total"] == 0
    assert Enum.all?(preview["rules"], &(&1["status"] == "no_inventory"))
  end

  test "a controller superseded by another generation cannot approve a stale file" do
    binding = Application.fetch_env!(:mondek, :notification_generation)
    on_exit(fn -> Application.put_env(:mondek, :notification_generation, binding) end)
    Application.put_env(:mondek, :notification_generation, {-1, nil})
    request(manifest(), %{}, 503)
  end

  test "review rejects changed permissions, endpoint identity, stale inventory and bad tokens" do
    project = manifest()
    token = request(project)["review_token"]
    request(Map.put(project, "mappings", []), %{"review_token" => token}, 409)
    request(project, %{"review_token" => "bad"}, 409)
    config = Application.fetch_env!(:mondek, :notification_destinations)

    Application.put_env(
      :mondek,
      :notification_destinations,
      put_in(config, [:destinations, "a", :label], "renamed")
    )

    assert request(project, %{"review_token" => token})["valid"]

    Application.put_env(
      :mondek,
      :notification_destinations,
      put_in(config, [:destinations, "a", :url], "https://example.invalid/new")
    )

    request(project, %{"review_token" => token}, 409)
    Application.put_env(:mondek, :notification_destinations, config)
    Repo.update_all(ResultStream, set: [retired_at: at()])
    request(project, %{"review_token" => token}, 409)

    assert Enum.find(request(project)["rules"], &(&1["id"] == "checks"))["status"] ==
             "no_inventory"
  end

  test "missing output authority blocks, exact exclusions are separate and do not widen access" do
    project = put_in(manifest(), ["mappings", Access.at(0), "match", "source_id"], "other")
    preview = request(project)
    refute preview["valid"]
    assert preview["blocked"] == 3
    blocked = Enum.filter(preview["rows"], &(&1["reason"] == "unmapped"))
    assert length(blocked) == 3
    assert Enum.all?(blocked, &(&1["actions"] == []))
    ids = Enum.map(blocked, & &1["block_selector"])
    excluded = request(Map.put(project, "intentional_blocks", ids))
    assert excluded["valid"]
    assert excluded["excluded"] == 3
    stale = Map.put(hd(ids), "output_key", "typo")
    invalid = request(Map.put(project, "intentional_blocks", [stale | ids]))
    refute invalid["valid"]
    assert invalid["unknown_blocks"] == [stale]
    runner = "runner:" <> control()["installation_id"]
    assert request(Map.put(project, "intentional_blocks", [runner | ids]))["excluded"] == 4

    for bad <- [
          hd(blocked)["scope"],
          Map.delete(hd(ids), "check_key"),
          Map.put(hd(ids), "environment", "prod")
        ] do
      request(Map.put(project, "intentional_blocks", [bad]), %{}, 422)
    end
  end

  test "file mode and the operator receiver are required even when delivery is paused" do
    previous = Application.get_env(:mondek, :notification_adapter, :webhook)
    on_exit(fn -> Application.put_env(:mondek, :notification_adapter, previous) end)
    Application.put_env(:mondek, :notification_adapter, :off)
    Application.delete_env(:mondek, :notification_destinations)
    report = request(manifest())
    refute report["delivery_enabled"]
    refute report["file_mode"]
    refute report["valid"]
    refute report["operator_notice"]["available"]
    assert report["missing_destinations"] == ~w(a b c)
    assert report["missed_immediate"] == 3
  end

  test "mounted file review distinguishes renames, replacement, removal and aliases", %{
    tmp_dir: dir
  } do
    key = "MONDEK_NOTIFICATION_CONFIG_FILE"
    previous = System.get_env(key)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)

    path = Path.join(dir, "receivers.json")
    System.put_env(key, path)
    file = File.read!(path) |> Jason.decode!()
    [a, b, c] = file["destinations"]

    write = fn items ->
      File.write!(path, Jason.encode!(%{file | "revision" => 123, "destinations" => items}))
    end

    write.([%{a | "label" => "private-label"}, b, c])
    preview = request(manifest())
    assert preview["mounted_status"] == "compatible"
    assert preview["operator_notice"]["mounted_available"]

    batch = %{
      "id" => "services",
      "recipient" => "ops",
      "priority" => 1,
      "match" => %{"kind" => "health", "urgency" => "routine"},
      "destinations" => ["a"],
      "batch" => %{}
    }

    project = Map.update!(manifest(), "routes", &[batch | &1])
    before = request(project)
    write.([Map.put(a, "template", "teams"), b, c])
    request(project, %{"review_token" => before["review_token"]}, 409)
    drift = request(project)
    refute drift["valid"]
    assert drift["mounted_status"] == "changed"
    assert drift["changed_destinations"] == ["a"]
    assert Enum.any?(drift["batching"]["warnings"], &(&1 =~ "from json to teams"))
    assert request(manifest())["mounted_status"] == "compatible"

    write.([a, %{b | "url" => "https://example.invalid/never-expose/replaced"}])
    request(manifest(), %{"review_token" => preview["review_token"]}, 409)
    changed = request(manifest())
    refute changed["valid"]
    assert changed["changed_destinations"] == ~w(b c)
    refute changed["operator_notice"]["mounted_available"]
    assert changed["operator_notice"]["available"]
    write.([a, %{b | "url" => a["url"]}, c])
    assert request(manifest())["mounted_status"] == "invalid"
  end

  test "the published example diagnoses missing destination IDs without disclosing configuration" do
    example =
      Path.expand("../../../examples/notification-urgency/review.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    report = request(example["manifest"])
    assert report["missing_destinations"] == ~w(backup-mail ops-mail pager)
    refute report["valid"]
  end

  test "reject overbroad permissions, cross-recipient destinations and malformed policies" do
    p = manifest()

    for bad <- [
          update_in(p, ["mappings", Access.at(0), "match"], &Map.delete(&1, "runner_id")),
          put_in(p, ["mappings", Access.at(0), "match", "severity"], "CRIT"),
          put_in(p, ["routes", Access.at(0), "destinations"], ["unknown"]),
          put_in(p, ["routes", Access.at(0), "match", "impact_key"], "unsafe"),
          update_in(
            p,
            ["recipients"],
            &[%{"id" => "ops2", "destinations" => ["a"], "fallback" => "a"} | &1]
          ),
          Map.put(p, "active", true)
        ] do
      request(bad, %{}, 422)
    end
  end
end
