# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringQualificationTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    CorrelationCredit,
    MonitoringGap,
    MonitoringIncident,
    MonitoringLoss,
    MonitoringMembership,
    MonitoringNoticeMember,
    NotificationComparisonFixture,
    NotificationDelivery,
    NotificationFanout,
    NotificationOwnership,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationQualification,
    NotificationTransactions,
    ResultStream,
    RoutedNotificationWorker
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    NotificationComparisonFixture.install!()
    original = Application.fetch_env(:mondek, :routed_notifications)

    on_exit(fn ->
      case original do
        :error -> Application.delete_env(:mondek, :routed_notifications)
        {:ok, value} -> Application.put_env(:mondek, :routed_notifications, value)
      end

      NotificationTransactions.reserve(false)
    end)

    Application.put_env(:mondek, :routed_notifications, true)

    manifest = NotificationPolicy.snapshot!(1).manifest

    extra = %{
      Enum.find(manifest["mappings"], &(&1["match"]["kind"] == "runner"))
      | "id" => "runner-support",
        "recipient" => "support"
    }

    manifest = Map.update!(manifest, "mappings", &[extra | &1])
    {:ok, preview} = NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 2} =
      NotificationPolicy.install(manifest, preview.review_token, 1, "operator", live: true)

    :ok
  end

  defp outage do
    {:ok, _} = MonitoringLoss.reconcile(at())
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86_400))

    [[event]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring'").rows

    {event, Repo.all(from g in MonitoringGap, select: g.identity)}
  end

  test "each interruption and endpoint keeps its obligation, job, membership and credit across page replay" do
    sample = Repo.one!(from s in ResultStream, order_by: s.id, limit: 1)

    for i <- 1..36 do
      Repo.insert!(%ResultStream{
        assignment_id: sample.assignment_id,
        result_key: "extra-#{i}",
        label: "Extra #{i}",
        target: sample.target
      })
    end

    {event, gaps} = outage()
    assert length(gaps) == 39
    {:ok, rows} = NotificationQualification.stage(event)
    assert length(rows) == 78

    assert MapSet.new(rows, &{&1.projection["fact"], &1.projection["destination"]}) ==
             MapSet.new(for gap <- gaps, d <- ~w(a b), do: {gap, d})

    [first | _] = rows
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(first.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :failed)
    assert {:ok, replay} = NotificationQualification.stage(event)
    assert Enum.map(replay, & &1.id) == Enum.map(rows, & &1.id)
    members = Repo.all(MonitoringNoticeMember)
    credits = Repo.all(CorrelationCredit)
    assert length(members) == 78
    assert length(credits) == 78

    assert MapSet.new(members, &{&1.occurrence_id, &1.gap_id, &1.position}) ==
             MapSet.new(rows, &{&1.id, &1.projection["fact"], 1})

    by_id = Map.new(credits, &{&1.occurrence_id, &1})

    jobs = Repo.all(from j in Oban.Job, where: j.worker == ^inspect(RoutedNotificationWorker))
    assert length(jobs) == 78
    assert MapSet.new(jobs, & &1.args["occurrence_id"]) == MapSet.new(rows, & &1.id)

    for o <- rows do
      assert o.obligation_id == o.id
      credit = Map.fetch!(by_id, o.id)
      assert credit.limit == Application.get_env(:mondek, :notification_max_attempts, 100)
      assert credit.epoch == 1
      assert credit.spent == if(o.id == first.id, do: 1, else: 0)
    end
  end

  test "an attempted legacy endpoint or alias retains just its own gaps" do
    {event, [direct, renamed, free]} = outage()
    target = NotificationDelivery.named_target("a")
    prior = %{target | destination: "webhook:former"}

    Repo.query!(
      "INSERT INTO notification_endpoint_aliases(identity,destination_identity) SELECT identity,$2 FROM notification_endpoint_aliases WHERE destination_identity=$1",
      [NotificationOwnership.key(target), NotificationOwnership.key(prior)]
    )

    owner = Repo.one!(MonitoringIncident)

    for {gap, dest} <- [{direct, target}, {renamed, prior}] do
      row =
        Repo.insert!(%Occurrence{
          monitoring_incident_id: owner.id,
          kind: "firing",
          attention_revision: 1,
          payload: dest.payload,
          destination: dest.destination,
          inserted_at: at()
        })

      MonitoringMembership.link!(row.id, [gap])
      Repo.insert!(%Attempt{occurrence_id: row.id, status: "started", started_at: at()})
    end

    assert {:ok, rows} = NotificationQualification.stage(event)
    assert length(rows) == 4

    assert MapSet.new(rows, &{&1.projection["fact"], &1.projection["destination"]}) ==
             MapSet.new([{direct, "b"}, {renamed, "b"}, {free, "a"}, {free, "b"}])

    assert {:ok, ^rows} = NotificationQualification.stage(event)
  end
end
