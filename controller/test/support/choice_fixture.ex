# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ChoiceFixture do
  @moduledoc false
  alias Mondek.{
    NotificationDispatch,
    NotificationStagingWorker,
    NotificationProvider,
    NotificationQualification,
    NotificationFanout,
    NotificationComparisonFixture,
    Repo
  }

  import Mondek.Fixtures
  import ExUnit.Assertions
  defp rows(sql), do: Repo.query!(sql).rows

  def setup_choice(dir, receiver \\ "http://127.0.0.1:12345") do
    NotificationFanout.configure(dir, receiver)
    connect()
    NotificationComparisonFixture.install!()
    ExUnit.Callbacks.on_exit(fn -> Mondek.NotificationTransactions.reserve(false) end)
    manifest = Mondek.NotificationPolicy.snapshot!(1).manifest
    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 2} =
      Mondek.NotificationPolicy.install(manifest, preview.review_token, 1, "operator", live: true)

    assert disposition(ingest(measurement("CRIT"))) == "current"

    [[event, episode]] =
      rows("SELECT event_id::text,evidence->>'incident_id' FROM notification_decision_work")

    %{event: event, episode: episode}
  end

  def private_provider(dir, timeout) do
    key = "MONDEK_NOTIFICATION_DECISIONS_CONFIG"
    old = System.get_env(key)
    path = Path.join(dir, "private.json")

    ExUnit.Callbacks.on_exit(fn ->
      if old, do: System.put_env(key, old), else: System.delete_env(key)
      Mondek.NotificationTransactions.reserve(false)
    end)

    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Bandit, plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0},
          id: :private_provider
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    profile = %{
      id: "advisor",
      url: "http://127.0.0.1:#{port}/choose",
      bearer_token: "private-token",
      timeout_ms: timeout,
      reasons: ["urgent"],
      inputs: ~w(menu health),
      audiences: %{ops: ~w(menu health)},
      context: %{},
      roles: [%{recipient: "ops", destination: "a", urgency: "immediate", role: "page_owner"}]
    }

    File.write!(path, Jason.encode!(profile))
    File.chmod!(path, 0o600)
    System.put_env(key, path)

    {path, profile}
  end

  def group do
    omit = %{"recipient" => "ops", "destination" => "a"}

    %{
      "id" => "group",
      "routes" => ["ops-page"],
      "selectable" => [],
      "alternatives" => [
        %{
          "id" => "silent",
          "sends" => [],
          "omissions" => [Map.put(omit, "disposition", "until_change")]
        },
        %{
          "id" => "later",
          "sends" => [],
          "omissions" => [Map.merge(omit, %{"disposition" => "defer", "seconds" => 60})]
        }
      ]
    }
  end

  def additional(
        count,
        stage \\ fn event ->
          assert {:ok, [_]} = NotificationStagingWorker.stage_choices(event, [group()], 0, 1)
        end
      ) do
    count |> assignments() |> fire(stage)
  end

  def assignments(count) do
    ids =
      for i <- 1..count do
        {:ok, a} =
          create_source_fixture("service", "Choice #{i}", %{
            "path" => "/",
            "warn_percent" => 80,
            "crit_percent" => 90
          })

        a["id"]
      end

    {:ok, _} = connect(%{"prepared" => Map.new(ids, &{&1, 1})})

    ids
  end

  def fire(ids, stage) do
    for id <- ids do
      report = measurement("CRIT", 1, %{"assignment_id" => id})
      assert disposition(ingest(report)) == "current"

      [[event]] =
        Repo.query!(
          "SELECT id::text FROM notification_events WHERE replay_key=$1 AND kind='individual'",
          [report["id"]]
        ).rows

      stage.(event)
    end
  end

  def dispatch(dir) do
    %{event: event} = setup_choice(dir)
    groups = [group()]
    assert {:ok, [_]} = NotificationStagingWorker.stage_choices(event, groups, 0, 1)
    provider(event, groups, %{{"ops", "a", "immediate"} => "page_owner"})
  end

  def provider(event, groups, roles) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    [[id]] = rows("SELECT id FROM notification_selections")

    profile = %{
      provider_id: "fixture",
      roles: roles,
      context: %{},
      reasons: ["urgent"]
    }

    {:ok, approval} =
      NotificationQualification.with_choice(event, fn c ->
        p = Mondek.NotificationChoiceGroup.compile!(c.project, groups)

        input = %{
          kind: if(c.kind == "condition", do: :condition, else: :individual),
          episode_id: c.evidence["incident_id"] || c.owner,
          event_ids: [event],
          facts: c.evidence["facts"]
        }

        [set] = Mondek.NotificationPartitions.plan(c.revision, p, p, [input], c.available)
        NotificationProvider.review(hd(set.decisions), profile).permission
      end)

    allowed = MapSet.new([approval, :health])
    source = NotificationDispatch.new_source()

    config = %{
      profile: profile,
      provider_id: "fixture",
      url: "http://127.0.0.1:#{port}/choose",
      bearer_token: "fixture-token",
      permissions: %{provider: allowed, audiences: %{"ops" => allowed}},
      groups: groups,
      controls: 1,
      material: 0,
      timeout_ms: 2000
    }

    NotificationDispatch.publish(source, config)
    %{source: source, id: id, event: event, config: config}
  end

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    request = Jason.decode!(body)
    send(owner, {:request, self(), request, Plug.Conn.get_req_header(conn, "idempotency-key")})

    data =
      receive do
        {:reply, index} when is_integer(index) ->
          Jason.encode!(%{
            version: 1,
            request_id: request["request_id"],
            choice: Enum.at(request["outcomes"], index)["handle"],
            reason: "urgent"
          })

        :abstain ->
          Jason.encode!(%{
            version: 1,
            request_id: request["request_id"],
            choice: "abstain",
            reason: "urgent"
          })

        :oversized ->
          String.duplicate("x", 1025)

        :outage ->
          :outage

        :invalid ->
          "bad"
      after
        3000 -> "expired"
      end

    if data == :outage,
      do: Plug.Conn.send_resp(conn, 503, "unavailable"),
      else:
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, data)
  end
end
