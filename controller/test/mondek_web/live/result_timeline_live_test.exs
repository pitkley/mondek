# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ResultTimelineLiveTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Mondek.{Maintenance, ResultTimeline, ResultStream}
  @endpoint MondekWeb.Endpoint

  setup do
    connect()
    %{stream: Repo.get_by!(ResultStream, result_key: "capacity")}
  end

  defp sample(health, sequence) do
    time = Monitoring.iso(DateTime.add(at(), sequence - 10))

    measurement(health, sequence, %{"evaluated_at" => time, "started_at" => time})
    |> put_in(["results", Access.at(0), "source_at"], time)
  end

  test "one upload preserves opening, recovery, renewed failure and flapping order", %{stream: s} do
    reports =
      for {health, i} <- Enum.with_index(~w(WARN OK CRIT OK WARN), 1), do: sample(health, i)

    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())
    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())
    events = ResultTimeline.load(s.id, at()).events

    assert for(e <- events, e.type == :measurement, do: e.id) ==
             Enum.reverse(Enum.map(reports, & &1["id"]))

    assert for(e <- events, e.type in [:opened, :closed, :flap], do: e.type) == [
             :flap,
             :opened,
             :closed,
             :opened,
             :closed,
             :opened
           ]

    assert Enum.find(events, &(&1.type == :flap)).link == {:measurement, List.last(reports)["id"]}

    assert Enum.find(events, &(&1.type == :measurement)).source ==
             List.last(reports)["started_at"]

    assert Enum.any?(events, &(&1.type == :qualified and &1.health == "CRIT"))

    assert ResultTimeline.load(Repo.get_by!(ResultStream, result_key: "readiness").id, at()).events ==
             []
  end

  test "controls, gaps and attempts keep their own scope and identities", %{stream: s} do
    assert disposition(ingest(sample("CRIT", 1))) == "current"
    notice = Repo.one!(Occurrence)

    for {status, t} <- [{"failed_or_ambiguous", 1}, {"accepted", 3}] do
      Repo.insert!(%Attempt{
        occurrence_id: notice.id,
        status: status,
        started_at: DateTime.add(at(), t),
        finished_at: DateTime.add(at(), t + 1)
      })
    end

    assert {:ok, _} =
             reviewed_acknowledgement_fixture(
               notice.incident_id,
               120,
               "Investigating",
               DateTime.add(at(), 5)
             )

    {:ok, seed} = Maintenance.seed(s.assignment_id, nil, at())
    p = Map.put(seed["proposal"], "reason", "Scheduled repair")
    {:ok, review} = Maintenance.preview(p, 1, at())
    {:ok, window} = Maintenance.apply(review["review_token"], p, at())
    assert disposition(ingest(sample("OK", 16), DateTime.add(at(), 6))) == "current"
    events = ResultTimeline.load(s.id, DateTime.add(at(), 86400)).events
    assert Enum.any?(events, &(&1.type == :measurement && &1.gap))

    assert Enum.any?(
             events,
             &(&1.type == :attempt and &1.health == "CRIT" and &1.channel == "Webhook")
           )

    assert for(e <- events, e.type == :attempt, do: {e.kind, e.link}) ==
             [
               {"accepted", {:notification, notice.id}},
               {"failed_or_ambiguous", {:notification, notice.id}}
             ]

    assert for(e <- events, e.type == :acknowledgement, do: e.kind) == [
             "acknowledgement_ended",
             "acknowledgement"
           ]

    assert for(e <- events, e.link == {:maintenance, window["id"]}, do: e.type) == [
             :maintenance_ended,
             :maintenance_started
           ]
  end

  test "interleaved runner sequences do not imply a measurement gap", %{stream: s} do
    assert disposition(ingest(sample("CRIT", 1))) == "current"
    assert disposition(ingest(sample("OK", 9))) == "current"
    events = ResultTimeline.load(s.id, at()).events
    refute Enum.any?(events, & &1[:gap])
  end

  test "unknown and late reports cannot supply qualified health", %{stream: s} do
    assert disposition(ingest(sample("CRIT", 1))) == "current"
    assert disposition(ingest(sample("OK", 2), DateTime.add(at(), 3600))) == "current"
    unknown = sample("UNKNOWN", 3) |> put_in(["results", Access.at(0), "source_at"], nil)
    assert disposition(ingest(unknown, DateTime.add(at(), 3601))) == "current"
    events = ResultTimeline.load(s.id, DateTime.add(at(), 3602)).events
    assert for(e <- events, e.type == :qualified, do: e.health) == ["CRIT"]
    assert for(e <- events, e.type == :measurement, do: e.health) == ["UNKNOWN", "OK", "CRIT"]
  end

  test "the latest hundred readings are bounded before merging with retained incident history", %{
    stream: s
  } do
    set_notification_adapter(:off)

    for indices <- Enum.chunk_every(1..101, 10) do
      reports = for i <- indices, do: sample(if(rem(i, 2) == 0, do: "OK", else: "CRIT"), i)

      assert {:ok, _} =
               Monitoring.ingest(envelope(reports), DateTime.add(at(), List.last(indices) - 10))
    end

    history = ResultTimeline.load(s.id, DateTime.add(at(), 101))
    assert history.bounded
    assert Enum.count(history.events, &(&1.type == :measurement)) == 100
    assert Enum.count(history.events, &(&1.type == :opened)) == 3
    assert Enum.count(history.events, &(&1.type == :closed)) == 2
    refute Enum.any?(history.events, &(&1.type == :queued))
  end

  test "both result surfaces filter and page the same bounded history", %{stream: s} do
    reports =
      for {health, i} <- Enum.with_index(~w(WARN OK CRIT OK WARN OK CRIT OK WARN OK), 1),
          do: sample(health, i)

    assert {:ok, _} = Monitoring.ingest(envelope(reports), at())

    for {path, body} <- [
          {"/results/#{s.id}", "#overview-panel"},
          {"/results/#{s.id}/full", "#preview-result-page"}
        ] do
      {:ok, view, _} = live(build_conn(), path)
      scope = body <> " [data-result-timeline]"
      assert has_element?(view, scope, "Investigation timeline")
      assert has_element?(view, scope <> " a", "Open notification")
      view |> form(scope <> " form", category: "measurements") |> render_change()
      assert has_element?(view, scope <> " [data-timeline-event=measurement]", "Reported Healthy")
      refute has_element?(view, scope <> " a", "Open notification")
      view |> element(scope <> " button", "Next") |> render_click()
      assert has_element?(view, scope <> " details", "Observation #{hd(reports)["id"]}")
      assert has_element?(view, scope <> " details", "Real sample in contract fixture")
      view |> form(scope <> " form", category: "stability") |> render_change()
      assert has_element?(view, scope <> " [data-timeline-event=flap]", "Flapping started")
      refute has_element?(view, scope <> " button", "Next")
      view |> form(scope <> " form", category: "notifications") |> render_change()
      view |> element(scope <> " [data-timeline-event]:first-child a") |> render_click()
      assert has_element?(view, "#overview-panel [data-notification-body]")
      view |> element("#overview-panel [data-overview-close]") |> render_click()
      assert has_element?(view, scope, "Investigation timeline")
    end
  end
end
