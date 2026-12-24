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
    NotificationStagingWorker,
    NotificationTransactions,
    ResultStream,
    RoutedNotificationWorker
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    NotificationFanout.configure(dir)
    connect()
    NotificationComparisonFixture.install!()

    on_exit(fn ->
      NotificationTransactions.reserve(false)
    end)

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

  defp expand(range \\ 1..36) do
    sample = Repo.one!(from s in ResultStream, order_by: s.id, limit: 1)

    for i <- range do
      Repo.insert!(%ResultStream{
        assignment_id: sample.assignment_id,
        result_key: "extra-#{i}",
        label: "Extra #{i}",
        target: sample.target
      })
    end
  end

  defp staging_job(event) do
    [[id]] =
      Repo.query!("SELECT staging_job FROM notification_decision_work WHERE event_id=$1", [
        Ecto.UUID.dump!(event)
      ]).rows

    if id, do: Repo.get!(Oban.Job, id)
  end

  defp routed_jobs do
    Repo.all(from j in Oban.Job, where: j.worker == ^inspect(RoutedNotificationWorker))
  end

  test "a page yields its slot, fences old retries, and rolls its cursor back with its openings" do
    expand()
    {event, _} = outage()
    first = staging_job(event)
    assert first.queue == "monitoring_staging"

    assert {:error, :rollback} =
             Repo.transaction(fn ->
               :ok = NotificationStagingWorker.perform(first)
               assert Repo.aggregate(Occurrence, :count) == 32
               assert staging_job(event).id > first.id
               Repo.rollback(:rollback)
             end)

    assert Repo.aggregate(Occurrence, :count) == 0
    assert staging_job(event) == first
    :ok = NotificationStagingWorker.perform(first)
    second = staging_job(event)
    assert second.id > first.id
    :ok = NotificationStagingWorker.perform(first)
    assert staging_job(event) == second
    assert Repo.aggregate(Occurrence, :count) == 32
    assert routed_jobs() == []
    :ok = NotificationStagingWorker.perform(second)
    assert Repo.aggregate(Occurrence, :count) == 64
    assert routed_jobs() == []
  end

  test "the next Routine event runs before the first event can take a second page" do
    expand()
    {event, _} = outage()
    first = staging_job(event)

    expand(37..37)
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 100_000))
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 186_400))
    other = Repo.one!(from j in Oban.Job, where: j.queue == ^first.queue and j.id != ^first.id)

    :ok = NotificationStagingWorker.perform(first)
    next = staging_job(event)
    assert first.id < other.id and other.id < next.id
    assert next.priority == other.priority
    :ok = NotificationStagingWorker.perform(other)
    assert length(routed_jobs()) == 2
    assert Enum.all?(routed_jobs(), &(&1.args["monitoring_event"] == other.args["event_id"]))
    assert staging_job(event) == next
  end

  test "continuous changes cannot rewind the cursor or starve the opening" do
    expand()
    {event, _} = outage()

    for page <- 1..3 do
      job = staging_job(event)
      Repo.transaction(fn -> NotificationStagingWorker.enqueue!(event) end)
      :ok = NotificationStagingWorker.perform(job)
      if page < 3, do: assert(routed_jobs() == [])
    end

    assert [_, _] = opening = routed_jobs()

    for job <- opening do
      assert {:ok, _} = NotificationQualification.admit_monitoring(job)
    end

    assert 78 == Repo.aggregate(Attempt, :count)
    for _ <- 1..3, do: :ok = NotificationStagingWorker.perform(staging_job(event))
    assert is_nil(staging_job(event))
    assert Enum.sort(opening) == Enum.sort(routed_jobs())
    assert Repo.aggregate(Occurrence, :count) == 78
  end

  test "closing midway through replay revisits the first page before dispatch even before comparison" do
    expand()
    {event, _} = outage()
    for _ <- 1..3, do: :ok = NotificationStagingWorker.perform(staging_job(event))
    opening = routed_jobs()

    for job <- opening do
      {:ok, envelope} = NotificationQualification.admit_monitoring(job)

      {:ok, {:ok, :ok}} =
        Repo.transaction(fn -> Mondek.MonitoringDispatch.finish(envelope.id, :accepted, nil) end)
    end

    Repo.transaction(fn -> NotificationStagingWorker.enqueue!(event) end)
    :ok = NotificationStagingWorker.perform(staging_job(event))
    Repo.update_all(ResultStream, set: [retired_at: DateTime.add(at(), 86401)])
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86402))

    for _ <- 1..3 do
      :ok = NotificationStagingWorker.perform(staging_job(event))
      assert routed_jobs() -- opening == []
    end

    :ok = NotificationStagingWorker.perform(staging_job(event))
    assert is_nil(staging_job(event))
    assert [_, _] = routed_jobs() -- opening
    assert 78 == Repo.aggregate(from(o in Occurrence, where: o.kind == "resolved"), :count)
  end

  defp urgent_outage do
    manifest =
      Map.put(NotificationPolicy.snapshot!(2).manifest, "loss_overrides", [
        %{
          "id" => "page",
          "priority" => 1,
          "runner_id" => Mondek.Fixtures.control()["installation_id"],
          "recipient" => "support",
          "loss" => "immediate"
        }
      ])
      |> Map.update!(
        "routes",
        &[
          %{
            "id" => "urgent-support",
            "priority" => 1,
            "recipient" => "support",
            "match" => %{"kind" => "runner", "urgency" => "immediate"},
            "destinations" => ["b"]
          }
          | &1
        ]
      )

    {:ok, %{valid: true} = preview} = NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 3} =
      NotificationPolicy.install(manifest, preview.review_token, 2, "operator", live: true)

    expand()
    {event, _} = outage()
    job = staging_job(event)
    {event, job}
  end

  test "an ended first page does not consume the early slot" do
    {event, job} = urgent_outage()
    :ok = NotificationStagingWorker.perform(job)
    [first] = routed_jobs()
    row = Repo.get!(Occurrence, first.args["occurrence_id"])
    gap = Repo.get_by!(MonitoringGap, identity: row.projection["fact"])

    Repo.update_all(from(s in ResultStream, where: s.id == ^gap.details["stream_id"]),
      set: [retired_at: DateTime.add(at(), 86401)]
    )

    assert {:ok, :ended} = NotificationQualification.admit_monitoring(first)
    :ok = NotificationStagingWorker.perform(staging_job(event))
    assert [replacement] = routed_jobs() -- [first]
    assert {:ok, %{id: _}} = NotificationQualification.admit_monitoring(replacement)
  end

  test "a recipient-specific Immediate preference reserves a separate queue across pages" do
    {event, job} = urgent_outage()
    assert job.queue == "monitoring_staging_immediate"
    :ok = NotificationStagingWorker.perform(job)
    assert staging_job(event).queue == job.queue
    assert [early] = routed_jobs()
    assert early.args["first_page"] == [0, 0]
    assert {:ok, %{id: first, encoded: page}} = NotificationQualification.admit_monitoring(early)

    assert %{"initial" => true, "count" => 1} =
             Jason.decode!(page.payload["webhook_delivery"]["body"])

    assert 1 == Repo.aggregate(Attempt, :count)

    assert {:ok, {:ok, :ok}} =
             Repo.transaction(fn -> Mondek.MonitoringDispatch.finish(first, :accepted, nil) end)

    :ok = NotificationStagingWorker.perform(staging_job(event))
    assert [^early] = routed_jobs()
    :ok = NotificationStagingWorker.perform(staging_job(event))
    :ok = NotificationStagingWorker.perform(staging_job(event))
    assert [_, _] = remaining = routed_jobs() -- [early]

    for next <- remaining do
      assert {:ok, %{id: envelope, encoded: encoded}} =
               NotificationQualification.admit_monitoring(next)

      doc = Jason.decode!(encoded.payload["webhook_delivery"]["body"])

      if next.queue =~ "immediate" do
        assert %{"count" => 38, "active_count" => 39} = doc
      else
        assert doc["count"] == 39
        refute Map.has_key?(doc, "active_count")
      end

      assert {:ok, {:ok, :ok}} =
               Repo.transaction(fn ->
                 Mondek.MonitoringDispatch.finish(envelope, :accepted, nil)
               end)
    end

    assert 78 == Repo.aggregate(Attempt, :count)
    assert 78 == Repo.aggregate(from(o in Occurrence, where: o.status == "delivered"), :count)
    Repo.update_all(ResultStream, set: [retired_at: DateTime.add(at(), 86401)])
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(at(), 86402))
    Repo.transaction(fn -> NotificationStagingWorker.enqueue!(event) end)
    for _ <- 1..4, do: :ok = NotificationStagingWorker.perform(staging_job(event))
    assert [_, _] = (routed_jobs() -- remaining) -- [early]
    assert 78 == Repo.aggregate(from(o in Occurrence, where: o.kind == "resolved"), :count)
  end

  test "each interruption and endpoint keeps its obligation, membership and credit across page replay" do
    expand()
    {event, gaps} = outage()
    assert length(gaps) == 39
    {:ok, rows} = NotificationQualification.stage(event)
    assert length(rows) == 78

    assert MapSet.new(rows, &{&1.projection["fact"], &1.projection["destination"]}) ==
             MapSet.new(for gap <- gaps, d <- ~w(a b), do: {gap, d})

    [first | _] = rows
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit_routed(first.id)
    assert [] == Repo.query!("SELECT FROM notification_claims").rows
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

    jobs = routed_jobs()
    assert length(jobs) == 2
    assert Enum.all?(jobs, &(&1.args["monitoring_event"] == event))
    representatives = Map.new(rows, &{&1.id, &1.projection["destination"]})

    assert MapSet.new(jobs, &Map.fetch!(representatives, &1.args["occurrence_id"])) ==
             MapSet.new(~w(a b))

    for o <- rows do
      assert o.obligation_id == o.id
      credit = Map.fetch!(by_id, o.id)
      assert credit.limit == Application.get_env(:mondek, :notification_max_attempts, 100)
      assert credit.epoch == 1
      assert credit.spent == if(o.id == first.id, do: 1, else: 0)
    end
  end

  if System.get_env("MONDEK_BURST_PROFILE") == "1" do
    @tag burst_profile: true, timeout: 180_000
    test "five thousand interruptions never enter the shared claim ledger" do
      expand(1..4997)
      {event, gaps} = outage()
      assert length(gaps) == 5000
      {:ok, rows} = NotificationQualification.stage(event)
      assert length(rows) == 10000

      for job <- routed_jobs(),
          do: assert({:ok, %{id: _}} = NotificationQualification.admit_monitoring(job))

      assert Repo.exists?(Attempt)
      assert [] == Repo.query!("SELECT FROM notification_claims").rows
      assert [] == Repo.query!("SELECT FROM notification_window_members").rows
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
