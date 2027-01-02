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
    refute conn.resp_body =~ "private_label"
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

  defp choice_manifest do
    project = manifest()
    [checks, _] = project["mappings"]

    group = %{
      "id" => "response",
      "routes" => ["page"],
      "selectable" => [%{checks | "id" => "backup-checks", "recipient" => "backup"}],
      "alternatives" => [
        %{
          "id" => "notify-backup",
          "sends" => [%{"recipient" => "backup", "destination" => "c", "urgency" => "routine"}],
          "omissions" => [
            %{"recipient" => "ops", "destination" => "b", "disposition" => "replaced"}
          ]
        },
        %{
          "id" => "wait",
          "sends" => [],
          "omissions" => [
            %{
              "recipient" => "ops",
              "destination" => "b",
              "disposition" => "defer",
              "seconds" => 300
            }
          ]
        }
      ]
    }

    project
    |> Map.put("version", 2)
    |> Map.put("choice_groups", [group])
    |> put_in(["routes", Access.at(0), "destinations"], ["b"])
    |> put_in(["operator", "destination"], "a")
    |> put_in(["recipients", Access.at(0), "destinations"], ~w(a b))
    |> Map.update!(
      "recipients",
      &(&1 ++ [%{"id" => "backup", "destinations" => ["c"], "fallback" => "c"}])
    )
  end

  test "private provider preview intersects audience grants and invalidates a changed private file",
       %{tmp_dir: dir} do
    connect()
    path = Path.join(dir, "provider.json")
    key = "MONDEK_NOTIFICATION_DECISIONS_CONFIG"
    prior = System.get_env(key)
    System.put_env(key, path)
    on_exit(fn -> if prior, do: System.put_env(key, prior), else: System.delete_env(key) end)
    project = put_in(choice_manifest(), ["choice_groups", Access.at(0), "provider"], "advisor")

    schema = %{
      "private_label" => %{
        "values" => ["private_label", "other"],
        "max_age_seconds" => 60,
        "transitions" => []
      }
    }

    config = %{
      id: "advisor",
      url: "https://private-label.invalid",
      bearer_token: "never-expose",
      timeout_ms: 1500,
      reasons: ["urgent"],
      roles: [
        %{recipient: "ops", destination: "b", urgency: "immediate", role: "page_owner"},
        %{recipient: "backup", destination: "c", urgency: "routine", role: "email_backup"}
      ],
      inputs: ~w(menu health requested_urgency capacity),
      audiences: %{ops: ~w(menu health capacity), backup: ~w(menu health)},
      context: %{
        capacity: %{
          required: true,
          mappings: %{
            Mondek.ContextEvidence.fingerprint(schema) => %{
              key: "private_label",
              values: %{"private_label" => "low"}
            }
          }
        }
      }
    }

    File.write!(path, Jason.encode!(config))
    File.chmod!(path, 0o600)
    preview = request(project)
    assert preview["delegation"]["capacity"]["omissions"]["active"] > 0
    row = Enum.find(preview["rows"], &(&1["selector"]["kind"] == "health"))
    [group] = row["choice_groups"]

    assert %{
             "id" => "advisor",
             "transport_timeout_ms" => 1500,
             "max_decision_ms" => 2000,
             "status" => "fallback_required_input",
             "inputs" => ~w(health menu),
             "audiences" => ~w(backup ops),
             "context" => [%{"approved" => false, "mapped" => false, "unknown" => "fallback"}],
             "outcomes" => [%{"send" => ["page_owner"]} | _]
           } = group["provider"]

    openai =
      Map.merge(config, %{
        url: Mondek.OpenAIDecisions.url(),
        timeout_ms: 5000,
        openai_requirements: %{"response" => %{"notify-backup" => %{"health" => "CRIT"}}},
        openai_instructions: "private-instructions"
      })

    duplicate =
      String.replace(
        Jason.encode!(openai),
        ~s("health":"CRIT"),
        ~s("health":"WARN","health":"CRIT")
      )

    File.write!(path, duplicate)
    request(project, %{}, 422)

    missing_release =
      put_in(
        %{openai | openai_requirements: %{"response" => %{"wait" => %{"capacity" => "low"}}}},
        [
          :context,
          :capacity,
          :mappings,
          Mondek.ContextEvidence.fingerprint(schema),
          :values,
          "other"
        ],
        "ample"
      )

    transitions = put_in(missing_release, [:context, :capacity, :release_on], [["low", "ample"]])
    File.write!(path, Jason.encode!(transitions))
    request(project)

    for bad <- [
          missing_release,
          %{config | timeout_ms: 2001},
          Map.delete(openai, :openai_instructions),
          Map.delete(openai, :openai_requirements),
          %{openai | openai_requirements: %{"response" => %{"unknown" => %{"health" => "WARN"}}}},
          %{openai | openai_requirements: %{"response" => %{"wait" => %{}}}},
          put_in(
            %{openai | openai_requirements: %{"response" => %{"wait" => %{"capacity" => "low"}}}},
            [:context, :capacity, :required],
            false
          ),
          %{openai | url: config.url, timeout_ms: 1500},
          %{openai | timeout_ms: 5001},
          %{openai | openai_instructions: " "}
        ] do
      File.write!(path, Jason.encode!(bad))
      request(project, %{}, 422)
    end

    File.write!(path, Jason.encode!(openai))
    reviewed = request(project)
    refute Jason.encode!(reviewed) =~ "private-instructions"

    assert Enum.any?(reviewed["rows"], fn r ->
             Enum.any?(
               r["choice_groups"] || [],
               &match?(
                 %{
                   "provider" => %{
                     "requirements" => %{"notify-backup" => %{"health" => "CRIT"}},
                     "protocol" => "openai_decisions",
                     "max_decision_ms" => 5000
                   }
                 },
                 &1
               )
             )
           end)

    File.write!(path, Jason.encode!(%{openai | openai_instructions: "changed"}))
    request(project, %{"review_token" => reviewed["review_token"]}, 409)
    File.write!(path, Jason.encode!(config))
    token = %{"review_token" => preview["review_token"]}
    reserved = Mondek.NotificationTransactions.status().reserved

    try do
      Mondek.NotificationTransactions.reserve(not reserved)
      assert request(project, token)["delegation"]["capacity"]["reserved"] != reserved
    after
      Mondek.NotificationTransactions.reserve(reserved)
    end

    File.write!(path, Jason.encode!(%{config | bearer_token: "rotated"}))
    request(project, token, 409)
    File.write!(path, Jason.encode!(%{config | audiences: %{ops: ["menu"]}}))
    request(project, %{}, 422)
    File.write!(path, Jason.encode!(config))
    a = hd(Repo.all(Assignment))
    definition = Mondek.Inventory.definition(a) |> Map.put("context_admitted", true)
    configuration = Repo.get_by!(Mondek.Configuration, assignment_id: a.id, generation: 1)

    Monitoring.change(configuration, %{
      definition: put_in(definition, ["outputs", Access.at(0), "context"], schema)
    })

    request(project, token, 409)

    File.write!(
      path,
      Jason.encode!(put_in(config, [:audiences, :backup], ~w(menu health capacity)))
    )

    assert Enum.any?(request(project)["rows"], fn row ->
             Enum.any?(
               row["choice_groups"] || [],
               &match?(
                 %{
                   "provider" => %{
                     "status" => "fallback_required_input",
                     "context" => [%{"mapped" => true, "complete" => false}]
                   }
                 },
                 &1
               )
             )
           end)

    File.chmod!(path, 0o644)
    request(project, %{}, 422)
  end

  test "reviewed choices are preview-only and do not route directly to selectable recipients" do
    connect()
    before = snapshot()
    project = choice_manifest()
    preview = request(project)
    assert preview["valid"]
    assert preview["status"] =~ "cannot apply"
    assert preview["missed_immediate"] == 0
    assert Enum.any?(preview["rules"], &(&1["id"] == "backup-checks" and &1["type"] == "mapping"))
    assert preview["proposed_selection"] == ~w(a b c)

    rows = Enum.filter(preview["rows"], &(&1["selector"]["kind"] == "health"))
    assert rows != []

    for row <- rows do
      assert "backup-checks" in row["mapping_ids"]
      refute "backup" in row["excluded_recipients"]
      refute Enum.any?(row["actions"], &(&1["recipient"] == "backup"))

      assert [
               %{
                 "id" => "response",
                 "severity" => "CRIT",
                 "selectable" => ["backup"],
                 "status" => "ready",
                 "decision_required" => true,
                 "fallback" => [
                   %{"recipient" => "ops", "destination" => "b", "urgency" => "immediate"}
                 ],
                 "alternatives" => alternatives
               }
             ] = row["choice_groups"]

      assert %{
               "sends" => [
                 %{
                   "recipient" => "backup",
                   "destination" => "c",
                   "requested_urgency" => "immediate",
                   "receiver_text" => "Immediate requested · Routine selected",
                   "urgency" => "routine",
                   "batch_window_seconds" => nil,
                   "exact_case_eligible" => false
                 }
               ]
             } = Enum.find(alternatives, &(&1["id"] == "notify-backup"))

      assert %{"sends" => [], "omissions" => [%{"disposition" => "defer", "seconds" => 300}]} =
               Enum.find(alternatives, &(&1["id"] == "wait"))
    end

    token = preview["review_token"]
    revision = preview["revision"]
    apply = %{manifest: project, review_token: token, revision: revision}
    assert command("apply", apply, 422)["error"]["code"] == "invalid_request"

    assert {:error, :invalid_project} =
             Mondek.NotificationPolicy.install(project, token, revision, "operator", live: true)

    assert Mondek.NotificationPolicy.active_revision!() == revision
    assert snapshot() == before
  end

  test "choice preview rejects unaccounted pages and flags an unavailable alternative endpoint" do
    connect()
    path = ["choice_groups", Access.at(0), "alternatives", Access.at(0)]
    project = choice_manifest()
    request(put_in(project, path ++ ["omissions"], []), %{}, 422)
    request(Map.put(project, "version", 1), %{}, 422)
    request(Map.delete(project, "choice_groups"), %{}, 422)

    changed =
      project
      |> put_in(["recipients", Access.at(1), "destinations"], ~w(c spare))
      |> put_in(path ++ ["sends", Access.at(0), "destination"], "spare")

    preview = request(changed)
    refute preview["valid"]
    assert preview["missing_destinations"] == ["spare"]
    assert "spare" in preview["proposed_selection"]

    assert Enum.any?(preview["rows"], fn row ->
             match?(
               [
                 %{
                   "status" => "fallback",
                   "reason" => "unavailable_destination",
                   "alternatives" => []
                 }
               ],
               row["choice_groups"]
             )
           end)
  end

  test "a scope denial removes selectable alternatives only for that output" do
    Mondek.NotificationPolicyFixture.reset!()
    on_exit(&Mondek.NotificationPolicyFixture.reset!/0)
    connect()
    project = choice_manifest()

    initial = request(project)
    id = Ecto.UUID.generate()

    [target | others] =
      Enum.filter(initial["rows"], &(&1["selector"]["kind"] == "health"))

    assert others != []

    assert {:ok, "pending"} =
             Mondek.NotificationRestrictions.deny(
               id,
               "backup",
               target["scope"],
               "operator"
             )

    request(project, %{"review_token" => initial["review_token"], "page" => 2}, 409)
    denied = request(project)
    rows = Map.new(denied["rows"], &{&1["scope"], &1})
    assert "backup" in rows[target["scope"]]["excluded_recipients"]
    refute "backup-checks" in rows[target["scope"]]["mapping_ids"]

    assert [%{"status" => "fallback", "decision_required" => false, "alternatives" => []}] =
             rows[target["scope"]]["choice_groups"]

    for row <- others do
      assert [%{"status" => "ready", "decision_required" => true}] =
               rows[row["scope"]]["choice_groups"]
    end

    assert {:ok, review} = Mondek.NotificationRestrictions.review_restore(id)

    assert {:ok, "cancelled"} =
             Mondek.NotificationRestrictions.cancel(id, review.review_token, "operator")

    request(project, %{"review_token" => denied["review_token"], "page" => 2}, 409)
    assert request(project, %{"review_token" => initial["review_token"]})["valid"]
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

  test "live incidents, impacts, acknowledgement and closure preserve review until generation changes" do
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
    request(project, paging, 409)
    paging = %{"review_token" => request(project)["review_token"]}
    Repo.update_all(ResultStream, set: [environment: "production"])
    request(project, paging, 409)
    Repo.update_all(ResultStream, set: [retired_at: at()])
    empty = request(project)
    Repo.update_all(ResultStream, set: [retired_at: nil])
    request(project, %{"review_token" => empty["review_token"]}, 409)
  end

  test "live validity is generation scoped and does not change policy review" do
    stream = hd(Repo.all(ResultStream))
    a = Repo.get!(Assignment, stream.assignment_id)
    Monitoring.change(a, %{authorized_generation: 1})
    project = manifest()
    initial = request(project)
    review = Map.take(initial, ["review_token"])

    row = fn ->
      Enum.find(request(project, review)["rows"], &(&1["selector"]["check_key"] == a.source_key))
    end

    now = DateTime.utc_now()
    deadline = DateTime.add(now, 60)

    e =
      Repo.insert!(%Mondek.ContextEvidence{
        stream_id: stream.id,
        key: "copy",
        generation: 1,
        schema_fingerprint: "schema",
        observation_id: Ecto.UUID.generate(),
        sequence: 1,
        source_at: DateTime.add(now, -60),
        value: "private-label",
        expires_at: deadline,
        version: 1,
        material_revision: 1
      })

    assert row.()["context_validity"] == [
             %{
               "key" => "copy",
               "status" => "current",
               "expires_at" => DateTime.to_iso8601(deadline)
             }
           ]

    e = Monitoring.change(e, %{expires_at: now})

    assert row.()["context_validity"] == [
             %{"key" => "copy", "status" => "unknown", "expires_at" => nil}
           ]

    Monitoring.change(e, %{generation: 2})
    refute row.()["context_validity"]
  end

  test "review binds both generations and admitted declarations, using desired only before authorization" do
    a = hd(Repo.all(Assignment))
    project = manifest()

    row = fn preview ->
      Enum.find(preview["rows"], &(&1["selector"]["check_key"] == a.source_key))
    end

    initial = request(project)
    assert %{"authorized_generation" => nil, "pending" => true} = row.(initial)["source_urgency"]
    definition = urgency_definition(a)
    config = Repo.get_by!(Mondek.Configuration, assignment_id: a.id, generation: 1)
    config = Monitoring.change(config, %{definition: Map.delete(definition, "urgency_admitted")})

    assert row.(request(project, Map.take(initial, ["review_token"])))["source_urgency"][
             "current"
           ] == %{}

    config = Monitoring.change(config, %{definition: definition})
    request(project, Map.take(initial, ["review_token"]), 409)
    admitted = request(project)

    assert [
             %{"preference" => %{"origin" => "source_check"}},
             %{"preference" => %{"origin" => "source_output"}}
           ] = row.(admitted)["actions"]

    assert row.(admitted)["warnings"] != []

    Monitoring.change(config, %{definition: put_in(definition, ["urgency", "warn"], "routine")})
    request(project, Map.take(admitted, ["review_token"]), 409)
    before_auth = request(project)
    Monitoring.change(a, %{authorized_generation: 1})
    request(project, Map.take(before_auth, ["review_token"]), 409)
    refute row.(request(project))["source_urgency"]["pending"]
  end

  defp urgency_definition(a) do
    Mondek.Inventory.definition(a)
    |> Map.put("urgency_admitted", true)
    |> Map.put("urgency", %{"warn" => "immediate"})
    |> put_in(["outputs", Access.at(0), "urgency"], %{"crit" => "routine"})
  end

  test "routing health follows authorization through a newly blocked Immediate and removal" do
    alias Mondek.NotificationRoutingHealth
    Mondek.NotificationPolicyFixture.reset!()
    Repo.query!("UPDATE notification_routing_health SET state='{}'")

    on_exit(fn ->
      Repo.query!("UPDATE notification_routing_health SET state='{}'")
      Mondek.NotificationTransactions.reserve(false)
      Mondek.NotificationPolicyFixture.reset!()
    end)

    connect()
    project = manifest() |> put_in(["defaults", "crit"], "routine") |> Map.put("routes", [])
    preview = request(project)

    command("apply", %{
      manifest: project,
      revision: preview["revision"],
      review_token: preview["review_token"]
    })

    a = hd(Repo.all(Assignment))

    for {generation, definition} <- [
          {2, urgency_definition(a)},
          {3, Mondek.Inventory.definition(a)}
        ] do
      Repo.insert!(%Mondek.Configuration{
        assignment_id: a.id,
        generation: generation,
        params: a.params,
        definition: definition,
        saved_at: at()
      })
    end

    a = Monitoring.change(a, %{desired_generation: 2})
    pending = request(project)
    row = Enum.find(pending["rows"], &(&1["selector"]["check_key"] == a.source_key))

    assert %{
             "authorized_generation" => 1,
             "desired_generation" => 2,
             "pending" => true,
             "current" => current,
             "desired" => %{"check" => %{"warn" => "immediate"}}
           } = row["source_urgency"]

    assert current == %{}
    assert [warning] = row["warnings"]
    assert warning =~ "authorized generation"
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert NotificationRoutingHealth.status().status == "clear"

    a = Monitoring.change(a, %{authorized_generation: 2})

    command(
      "apply",
      %{manifest: project, revision: pending["revision"], review_token: pending["review_token"]},
      409
    )

    assert request(project)["missed_immediate"] == 1
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert %{count: 1, status: "pending"} = NotificationRoutingHealth.status()
    a = Monitoring.change(a, %{desired_generation: 3})
    assert request(project)["missed_immediate"] == 1
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert NotificationRoutingHealth.status().count == 1

    Monitoring.change(a, %{authorized_generation: 3})
    assert request(project)["missed_immediate"] == 0
    assert :ok = NotificationRoutingHealth.perform(nil)
    assert NotificationRoutingHealth.status().status == "clear"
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
