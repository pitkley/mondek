# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEnvelopeTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    CaseControls,
    CorrelationCredit,
    Correlations,
    NotificationComparisonFixture,
    NotificationFanout
  }

  alias Mondek.NotificationQualification, as: Q
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = ctx do
    NotificationFanout.configure(dir)
    connect()
    NotificationComparisonFixture.install!(ctx[:protected_warn] == true)

    rows =
      for {health, key, index} <- [
            {"WARN", "capacity", 1},
            {"WARN", "readiness", 2},
            {if(ctx[:three_routine], do: "WARN", else: "CRIT"), "backlog", 3}
          ] do
        assignment = "10000000-0000-4000-8000-00000000000#{index}"

        r =
          measurement(health, 1, %{"assignment_id" => assignment})
          |> put_in(["results", Access.at(0), "key"], key)

        assert disposition(ingest(r)) == "current"

        [[id]] =
          Repo.query!("SELECT id::text FROM notification_events WHERE replay_key=$1", [r["id"]]).rows

        {:ok, [a, b]} = Q.stage(id)
        {a, b}
      end

    proposal = %{
      "action" => "create",
      "request_id" => Ecto.UUID.generate(),
      "title" => "Private title",
      "reason" => "Related",
      "episodes" =>
        Enum.map(rows, fn {o, _} -> %{"type" => "individual", "id" => o.incident_id} end)
    }

    {:ok, review} = Correlations.preview(proposal, at())
    {:ok, r} = Correlations.apply(review["review_token"], at())
    configure(r["case_id"], "enable")
    %{rows: rows, id: r["case_id"]}
  end

  defp configure(id, action) do
    {:ok, preview} =
      CaseControls.preview(
        id,
        %{"action" => action, "note" => "Reviewed", "request_id" => Ecto.UUID.generate()},
        at()
      )

    {:ok, _} = CaseControls.apply(preview["review_token"], at())
  end

  @tag three_routine: true
  test "a pending receipt needs the full ordered group even when only the last link is missing",
       %{rows: rows} do
    ids = Enum.map(rows, fn {o, _} -> o.id end)
    assert {:ok, envelope} = Q.admit_group(ids)

    job =
      Mondek.NotificationCaseProbe.new(%{"receipt" => %{"group" => envelope.id}})
      |> Oban.insert!()

    Mondek.NotificationEnvelope.bind!(envelope.id, job.id)
    assert :ok = Mondek.Upgrade.GroupReceipts.check!()

    for position <- 0..2 do
      assert {:error, :checked} =
               Repo.transaction(fn ->
                 %{num_rows: 1} =
                   Repo.query!(
                     "DELETE FROM notification_envelope_members WHERE envelope_id=$1 AND position=$2",
                     [Ecto.UUID.dump!(envelope.id), position]
                   )

                 assert_raise RuntimeError,
                              "Incomplete or inconsistent notification group evidence for job #{job.id}",
                              fn ->
                                Mondek.Upgrade.GroupReceipts.check!()
                              end

                 Repo.rollback(:checked)
               end)
    end

    assert :ok = Mondek.Upgrade.GroupReceipts.check!()
  end

  @tag protected_warn: true
  test "protected Routine warnings stay direct in either position", %{rows: [{a, _}, {b, _}, _]} do
    assert a.projection["protected"]
    refute b.projection["protected"]
    assert {:error, :incompatible} = Q.admit_group([a.id, b.id])
    assert {:error, :incompatible} = Q.admit_group([b.id, a.id])
    assert {:ok, {_, _, _}} = Q.admit(a.id)
  end

  test "membership, recipient and urgency are checked in both orders", %{
    rows: [{a, _}, {b, other}, {urgent, _}]
  } do
    for ids <- [[a.id, other.id], [urgent.id, a.id], [a.id, urgent.id], [a.id, a.id]] do
      assert {:error, :incompatible} = Q.admit_group(ids)
    end

    assert Repo.aggregate(Attempt, :count) == 0
    assert {:ok, envelope} = Q.admit_group([a.id, b.id])
    assert %{"count" => 2, "kind" => "exact_case"} = Jason.decode!(envelope.body)
    refute envelope.body =~ "Private title"
    refute envelope.body =~ "backlog"
    assert {:ok, :busy} = Q.admit(a.id)
    assert {:error, :incompatible} = Q.admit_group([a.id, b.id])
    assert {:ok, :ok} = Q.finish_group(envelope.id, :failed)
    assert {:ok, {_, _, _}} = Q.admit(a.id)
    assert Repo.get!(CorrelationCredit, a.id).spent == 2
    assert Repo.get!(CorrelationCredit, b.id).spent == 1
  end

  test "case acknowledgement holds direct Immediate work and every grouped member", %{
    id: id,
    rows: [{a, _}, {b, _}, {urgent, _}]
  } do
    configure(id, "acknowledge")
    assert {:ok, :held} = Q.admit(urgent.id)
    assert {:error, :held} = Q.admit_group([a.id, b.id])
    assert Repo.aggregate(Attempt, :count) == 0
  end
end
