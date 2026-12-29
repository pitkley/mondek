# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("../../profiles/notification_replay_examples.exs", __DIR__)

defmodule Mondek.NotificationReplayTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationReplay, NotificationReplayExamples}
  @page [{"ops", "pager", "immediate"}]
  @mail [{"backup", "mail", "routine"}]
  @required [{"ops", "pager", "failure"}]
  @owner [{"ops", "pager"}]

  test "every snapshot reconciles against the labelled actions and disclosure ceiling" do
    rows = NotificationReplayExamples.report()
    assert rows == NotificationReplayExamples.report()

    expected = [
      {:backup, @mail, "redundancy_available", "email"},
      {:reboot, [], "maintenance_expected", "silent"},
      {:urgent_warning, @page, "urgent", "fallback"},
      {:mixed, @mail ++ @page, "redundancy_available", "email"},
      {:disjoint, @page, :not_permitted, "fallback"},
      {:failed_email, @mail, "redundancy_available", "email"},
      {:late, @page, :reply_expired, "fallback"},
      {:invalid, @page, :invalid_reply, "fallback"},
      {:abstain, @page, :abstained, "fallback"},
      {:flap_start, [], "redundancy_available", "wait"},
      {:temporary_ok, [], nil, nil},
      {:suppressed_return, [], nil, nil},
      {:expired, @page, :not_permitted, "fallback"}
    ]

    {rows, [both, denied]} = Enum.split(rows, length(expected))
    assert both.example == :independent
    assert both.chosen == @mail
    assert both.fallback == [{"audit", "audit", "immediate"} | @page]
    assert both.missed == [] and denied.missed == []
    assert Enum.sort(Enum.map(both.selections, & &1.id)) == ["email", "quiet"]
    assert Enum.sum_by(both.decisions, & &1.calls) == 2
    assert denied.example == :audit_denied
    assert denied.chosen == [{"audit", "audit", "immediate"} | @mail]
    assert Enum.sort(Enum.map(denied.selections, & &1.id)) == ["email", "fallback"]
    assert Enum.sum_by(denied.decisions, & &1.calls) == 1

    assert Enum.filter(both.decisions, &(&1.groups == ["restore"])) ==
             Enum.filter(denied.decisions, &(&1.calls == 1))

    assert length(rows) == length(expected)

    for {row, {name, chosen, reason, choice}} <- Enum.zip(rows, expected) do
      assert row.example == name
      assert row.fallback == if(choice, do: @page, else: [])
      assert row.chosen == chosen
      assert row.simulated_failures == if(name == :failed_email, do: @mail, else: [])
      assert row.missed == []

      assert row.avoided ==
               if(name in [:backup, :reboot, :failed_email, :flap_start], do: @owner, else: [])

      assert row.evidence_expired == (name == :expired)

      if choice do
        assert [%{id: ^choice, omissions: omissions}] = row.selections
        assert length(omissions) == if(choice == "fallback", do: 0, else: 1)
        assert [%{reason: ^reason, calls: calls}] = row.decisions
        assert calls == if(name in [:disjoint, :expired], do: 0, else: 1)
      else
        assert row.selections == [] and row.decisions == []
      end
    end

    index = Map.new(rows, &{&1.example, &1})
    assert length(hd(index.reboot.selections).fact_ids) == 12

    assert Map.new(index.mixed.attribution, &{&1.destination, &1.fact_ids}) == %{
             "pager" => ["private"],
             "mail" => ["failure"]
           }

    assert hd(index.mixed.decisions).fact_ids == ["failure"]
    assert [%{omissions: [%{until: "2026-12-14T10:30:00Z"}]}] = index.flap_start.decisions
  end

  test "an urgent miss cannot count as a saving, including failed pages" do
    {m, [base, _, warn | _]} = NotificationReplayExamples.fixtures()

    for example <- [%{base | required_pages: @required}, %{warn | failed: ["pager"]}] do
      assert [%{avoided: [], missed: @required}] = NotificationReplay.run(m, [example])
    end
  end

  test "independent oracle rejects unexpected calls, fact codes and shifted clocks" do
    {m, [base | _]} = NotificationReplayExamples.fixtures()

    for example <- [
          %{base | disclosures: %{}},
          put_in(base, [:disclosures, {["restore"], ["failure"]}, "facts", "health"], "WARN"),
          %{base | delay_ms: -1}
        ] do
      assert_raise ArgumentError, fn -> NotificationReplay.run(m, [example]) end
    end
  end

  test "a page for the restricted fact cannot satisfy the visible failure" do
    {m, examples} = NotificationReplayExamples.fixtures()
    mixed = Enum.find(examples, &(&1.name == :mixed))

    assert [%{missed: []}, %{missed: @required, avoided: []}] =
             NotificationReplay.run(m, [mixed, %{mixed | required_pages: @required}])
  end

  test "redirects report the added interruption alongside the removed one" do
    original = %{recipient: "ops", destination: "pager", fact_ids: ["failure"]}
    redirected = %{original | recipient: "backup", destination: "on-call"}
    added = [{"backup", "on-call"}]

    score =
      NotificationReplay.interruptions([original], [redirected], @owner ++ added, %{
        failed: [],
        required_pages: []
      })

    assert score == %{avoided: @owner, added: added, missed: []}
  end
end
