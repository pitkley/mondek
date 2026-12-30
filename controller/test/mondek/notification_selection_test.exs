# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationSelectionTest do
  use Mondek.DataCase, async: false

  alias Mondek.{
    NotificationQualification,
    NotificationStagingWorker,
    NotificationSelection
  }

  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: Mondek.ChoiceFixture.setup_choice(dir)
  defp rows(sql), do: Repo.query!(sql).rows

  defp due do
    [[id]] =
      rows(
        "UPDATE notification_omissions SET due_at=clock_timestamp() WHERE state='waiting' RETURNING id"
      )

    id
  end

  defp defer_page(event) do
    assert {:ok, [_]} = stage(event, 0)
    [[id, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "later")
    id
  end

  test "a finite omission uses absolute eligibility, survives edits and expires once", %{
    event: event
  } do
    selection = defer_page(event)

    [[id, due, true]] =
      rows(
        "SELECT o.id,o.due_at,o.due_at=d.eligible+interval '60 seconds' FROM notification_omissions o JOIN notification_selections d ON d.id=o.selection_id"
      )

    assert {:ok, :stale} = Mondek.NotificationOmission.expire(id)
    assert {:ok, [_]} = stage(event, 1)
    [_, [revision, 1, nil]] = decisions()
    assert {:ok, :ok} = choose(revision, "silent")
    assert [[^due]] = rows("SELECT due_at FROM notification_omissions")
    assert ^id = due()
    assert {:ok, :expired} = Mondek.NotificationOmission.expire(id)
    assert {:ok, :stale} = Mondek.NotificationOmission.expire(id)
    assert {:ok, [page, _]} = stage(event, 2)
    assert page.projection["choice_id"] == selection
    assert {:ok, [^page, _]} = NotificationQualification.stage(event)
    assert length(decisions()) == 2
  end

  test "a stable failing flap end is the only current expiry boundary" do
    :ok = Mondek.FlappingPolicy.save("observe", 0)
    for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "CRIT", else: "OK"), t)
    first = sample("CRIT", 4)
    defer_page(first)

    for t <- 3700..3709 do
      time = Monitoring.iso(DateTime.add(at(), t))

      r =
        measurement("CRIT", t + 1, %{"evaluated_at" => time, "started_at" => time})
        |> put_in(["results", Access.at(0), "source_at"], time)

      assert disposition(ingest(r, DateTime.add(at(), t))) == "current"
    end

    [[last]] =
      rows(
        "SELECT event_id::text FROM notification_decision_work WHERE evidence#>>'{boundary,flap_event}'='ended'"
      )

    assert {:ok, [_]} = NotificationQualification.stage(last)
    assert {:ok, :expired} = Mondek.NotificationOmission.expire(due())
    assert {:ok, [page, _]} = NotificationQualification.stage(last)
    assert page.projection["event"] == last
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    assert {:ok, old} = NotificationQualification.stage(first)
    refute Enum.any?(old, &(&1.destination == "webhook:a" and &1.id != page.id))
    assert length(decisions()) == 1
  end

  test "editing a group label or alternative cannot restart a live deadline", %{event: event} do
    id = defer_page(event)
    [[before]] = rows("SELECT due_at FROM notification_omissions")

    group =
      Mondek.ChoiceFixture.group()
      |> Map.put("id", "edited")
      |> put_in(["alternatives", Access.at(1), "omissions", Access.at(0), "seconds"], 120)

    assert {:ok, [_]} = NotificationStagingWorker.stage_choices(event, [group], 0, 1)
    assert [[^id, 0, "later"]] = decisions()
    assert [[^before]] = rows("SELECT due_at FROM notification_omissions")
  end

  test "a stable recovery cancels unused timers", %{event: event} do
    defer_page(event)
    id = due()
    recovery = sample("OK", 1)
    assert {:ok, []} = NotificationQualification.stage(recovery)
    assert {:ok, :stale} = Mondek.NotificationOmission.expire(id)
    assert [["cancelled"]] = rows("SELECT state FROM notification_omissions")
  end

  test "a due page waits through acknowledgement without a fresh selection", %{event: event} do
    defer_page(event)

    ack = fn mode ->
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

    ack.("until_incident_ends")
    assert {:ok, :expired} = Mondek.NotificationOmission.expire(due())
    assert {:ok, []} = NotificationQualification.stage(event)
    ack.("end")
    assert {:ok, [page, _]} = NotificationQualification.stage(event)
    assert page.destination == "webhook:a"
    assert length(decisions()) == 1
  end

  defp warning_page_only do
    manifest = Mondek.NotificationPolicy.snapshot!(2).manifest
    [primary, secondary, runner] = manifest["mappings"]

    manifest =
      manifest
      |> put_in(["defaults", "warn"], "immediate")
      |> Map.put("mappings", [primary, put_in(secondary, ["match", "source_id"], "other"), runner])

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 3} =
      Mondek.NotificationPolicy.install(manifest, preview.review_token, 2, "operator", live: true)
  end

  test "a critical page does not erase the warning omission" do
    warning_page_only()
    sample("OK", 1)
    assert {:ok, []} = stage(sample("WARN", 2), 0)
    [[warn, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(warn, "silent")
    critical = sample("CRIT", 3)
    assert {:ok, []} = stage(critical, 0)
    [[^warn, 0, "silent"], [crit, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(crit, nil)
    assert {:ok, [page]} = NotificationQualification.stage(critical)
    assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
    assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    assert {:ok, []} = stage(sample("WARN", 4), 0)
    assert [[^warn, 0, "silent"], [^crit, 0, "fallback"]] = decisions()
    assert Repo.aggregate(Occurrence, :count) == 1
  end

  test "an old flap claim can age out without releasing its silence" do
    warning_page_only()
    :ok = Mondek.FlappingPolicy.save("observe", 0)
    for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "WARN", else: "OK"), t)
    first = sample("WARN", 4)
    assert {:ok, []} = stage(first, 0)
    [[id, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "silent")
    sample("OK", 5)
    obsolete = sample("WARN", 6)
    assert {:ok, []} = stage(obsolete, 0)
    sample("OK", 7)
    latest = sample("WARN", 8)
    assert {:ok, []} = stage(latest, 0)

    # Model completed comparison and staging for the three claims.
    rows(
      "UPDATE notification_decision_work SET due_at=NULL,staging_job=NULL WHERE event_id IN (SELECT event_id FROM notification_choice_claims)"
    )

    Mondek.NotificationEvent.prune!(DateTime.add(DateTime.utc_now(), 90, :day), 100)
    claims = rows("SELECT event_id::text FROM notification_choice_claims")
    assert [first] in claims
    assert [latest] in claims
    refute [obsolete] in claims
    sample("OK", 9)
    assert {:ok, []} = stage(sample("WARN", 10), 0)
    assert [[^id, 0, "silent"]] = decisions()
    assert Repo.aggregate(Occurrence, :count) == 0
  end

  for mode <- ~w(observe notify suppress_repeats) do
    test "silence needs no receipt across a temporary recovery under #{mode}" do
      warning_page_only()
      :ok = Mondek.FlappingPolicy.save(unquote(mode), 0)
      for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "WARN", else: "OK"), t)
      first = sample("WARN", 4)
      assert {:ok, []} = stage(first, 0)
      [[id, 0, nil]] = decisions()
      assert {:ok, :ok} = choose(id, "silent")
      sample("OK", 5)
      later = sample("WARN", 6)
      assert {:ok, []} = NotificationQualification.stage(later)
      assert Repo.aggregate(Occurrence, :count) == 0
      assert {:ok, []} = stage(later, 0)
      assert [[^id, 0, "silent"]] = decisions()
      assert [[nil, "waiting"]] = rows("SELECT due_at,state FROM notification_omissions")
      assert Repo.aggregate(Attempt, :count) == 0
    end

    test "expiry during temporary OK waits for the next failure under #{mode}" do
      :ok = Mondek.FlappingPolicy.save(unquote(mode), 0)
      for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "CRIT", else: "OK"), t)
      first = sample("CRIT", 4)
      id = defer_page(first)
      sample("OK", 5)
      assert {:ok, :expired} = Mondek.NotificationOmission.expire(due())
      assert {:ok, []} = NotificationQualification.stage(first)
      later = sample("CRIT", 6)
      assert {:ok, results} = NotificationQualification.stage(later)
      assert [page] = Enum.filter(results, &(&1.destination == "webhook:a"))
      assert page.projection["choice_id"] == id
      assert {:ok, {_, attempt, _}} = NotificationQualification.admit(page.id)
      assert {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
      sample("OK", 7)
      again = sample("CRIT", 8)
      assert {:ok, rows} = stage(again, 0)
      repeats = Enum.filter(rows, &(&1.destination == "webhook:a" and &1.id != page.id))
      assert length(repeats) == if(unquote(mode) == "suppress_repeats", do: 0, else: 1)
      assert [[^id, 0, "later"]] = decisions()
    end
  end

  defp stage(event, material) do
    NotificationStagingWorker.stage_choices(event, [Mondek.ChoiceFixture.group()], material, 1)
  end

  defp choose(id, vote), do: Repo.transaction(fn -> NotificationSelection.choose!(id, vote) end)

  defp decisions,
    do: rows("SELECT id,revision,outcome FROM notification_selections ORDER BY revision")

  test "concurrent staging keeps direct work independent and replays only the chosen baseline", %{
    event: e
  } do
    results = for _ <- 1..3, do: Task.async(fn -> stage(e, 0) end)
    assert [{:ok, [direct]} | rest] = Task.await_many(results)
    assert Enum.all?(rest, &(&1 == {:ok, [direct]}))
    assert direct.destination == "webhook:b"
    assert [[id, 0, nil]] = decisions()
    assert {:ok, [^direct]} = NotificationQualification.stage(e)
    assert {:ok, :ok} = choose(id, nil)
    assert {:ok, [page, ^direct]} = NotificationQualification.stage(e)
    assert {:ok, [^page, ^direct]} = stage(e, 1)
    assert {:ok, :stale} = choose(id, "silent")
    assert [[^id, 0, "fallback"]] = decisions()
    assert Repo.aggregate(Occurrence, :count) == 2
  end

  test "distinct material changes fence replies and exhaust the reassessment budget once", %{
    event: e
  } do
    assert {:ok, [direct]} = stage(e, 0)
    [[id, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "later")
    [[ceiling]] = rows("SELECT ceiling FROM notification_choice_scopes")
    assert ceiling
    for cursor <- [1, 1, 0, 2, 2, 3], do: assert({:ok, [^direct]} = stage(e, cursor))

    assert [[_, 0, "later"], [old, 1, "superseded"], [_, 2, "superseded"], [_, 3, nil]] =
             decisions()

    assert {:ok, :stale} = choose(old, "silent")
    assert {:ok, [page, ^direct]} = stage(e, 4)
    assert {:ok, [^page, ^direct]} = stage(e, 5)
    assert [_, _, _, _, [_, 4, "fallback"]] = decisions()
    assert [[^ceiling]] = rows("SELECT ceiling FROM notification_choice_scopes")
  end

  test "a due pending selection falls back before reassessment", %{event: e} do
    stage(e, 0)
    rows("UPDATE notification_selections SET deadline=clock_timestamp()")
    assert {:ok, [_, _]} = stage(e, 1)
    assert [[_, 0, "fallback"]] = decisions()
  end

  test "a staging job replay never sends an omitted baseline", %{event: e} do
    assert {:ok, [direct]} = stage(e, 0)
    [[id, 0, nil]] = decisions()
    job = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationStagingWorker")
    assert :ok = NotificationStagingWorker.perform(job)
    assert {:ok, :ok} = choose(id, "silent")
    Repo.transaction(fn -> NotificationStagingWorker.enqueue!(e) end)

    next =
      Repo.one!(
        from j in Oban.Job,
          where: j.worker == "Mondek.NotificationStagingWorker" and j.id != ^job.id
      )

    assert :ok = NotificationStagingWorker.perform(next)
    assert [^direct] = Repo.all(Occurrence)
    assert [[nil]] = rows("SELECT ceiling FROM notification_choice_scopes")
    assert [[^id, 0, "silent"]] = decisions()
  end

  defp reserve(context, fact, level, impact, material, options) do
    set = %{
      identity: {2, Map.get(context, :kind, :condition), context.episode, [context.event]},
      levels: %{fact => %{"severity" => level, "impact_key" => impact}}
    }

    menu = %{
      fact_ids: [fact],
      support: [{fact, %{}, Map.get(context, :pins, [])}],
      fallback: [%{recipient: "ops", destination: "a"}, %{recipient: "support", destination: "b"}],
      alternatives:
        if(options == [],
          do: [
            %{
              id: "silent",
              sends: [],
              omissions: [
                %{"recipient" => "ops", "destination" => "a", "disposition" => "until_change"}
              ]
            }
          ],
          else: options
        )
    }

    {:ok, id} =
      Repo.transaction(fn ->
        NotificationSelection.reserve!(
          set,
          menu,
          Map.get(context, :partition, "partition"),
          material,
          1,
          Mondek.NotificationScheduler.now(),
          2000,
          Map.get(context, :complete, true)
        )
      end)

    id
  end

  test "exact or narrowest covering severity and impacts inherit choices only within the episode",
       c do
    crit = reserve(c, "c", "CRIT", nil, 0, [])
    assert crit == reserve(c, "join", "WARN", nil, 0, [])
    impact = reserve(c, "impact", "WARN", "disk", 0, [])
    refute impact == crit
    higher = reserve(c, "higher", "CRIT", "disk", 0, [])
    refute higher in [crit, impact]
    assert impact == reserve(c, "lower", "WARN", "disk", 0, [])
    assert crit == reserve(c, "lower2", "WARN", nil, 0, [])
    refute crit == reserve(%{c | episode: Ecto.UUID.generate()}, "new", "WARN", nil, 0, [])
  end

  test "a large shared impact set fits the active scope index", c do
    reserve(c, "c", "CRIT", nil, 0, [])

    assert %{num_rows: 1} =
             Repo.query!("""
             UPDATE notification_choice_scopes SET
               impacts=ARRAY(SELECT 'impact:' || i FROM generate_series(1,128) i),
               impact_facts=ARRAY(SELECT gen_random_uuid()::text FROM generate_series(1,128))
             """)
  end

  test "a replacement cancels an earlier timer while keeping the page omitted", c do
    defer = %{
      id: "delay",
      sends: [],
      omissions: [
        %{"recipient" => "ops", "destination" => "a", "disposition" => "defer", "seconds" => 60}
      ]
    }

    replace = %{
      id: "mail",
      sends: [%{recipient: "backup", destination: "mail"}],
      omissions: [%{"recipient" => "ops", "destination" => "a", "disposition" => "replaced"}]
    }

    first = reserve(c, "c", "CRIT", nil, 0, [defer, replace])
    assert {:ok, :ok} = choose(first, "delay")
    next = reserve(c, "c", "CRIT", nil, 1, [defer, replace])
    assert {:ok, :ok} = choose(next, "mail")

    assert [[^next, nil, "waiting"]] =
             rows("SELECT selection_id,due_at,state FROM notification_omissions")

    assert [["mail"]] = rows("SELECT destination FROM notification_choice_sends")
  end

  test "two finite destinations mature independently", c do
    option = %{
      id: "delay",
      sends: [],
      omissions: [
        %{"recipient" => "ops", "destination" => "a", "disposition" => "defer", "seconds" => 60},
        %{
          "recipient" => "support",
          "destination" => "b",
          "disposition" => "defer",
          "seconds" => 120
        }
      ]
    }

    id = reserve(Map.put(c, :kind, :individual), "c", "CRIT", nil, 0, [option])
    assert {:ok, :ok} = choose(id, "delay")
    [[a], [b]] = rows("SELECT due_at FROM notification_omissions ORDER BY destination")
    assert DateTime.diff(b, a) == 60

    [[timer]] =
      rows("UPDATE notification_omissions SET due_at=now() WHERE destination='a' RETURNING id")

    assert {:ok, :expired} = Mondek.NotificationOmission.expire(timer)
    assert [[^b]] = rows("SELECT ceiling FROM notification_choice_scopes")
    assert [["a"]] = rows("SELECT destination FROM notification_choice_sends")

    [[last]] =
      rows("UPDATE notification_omissions SET due_at=now() WHERE destination='b' RETURNING id")

    assert {:ok, :expired} = Mondek.NotificationOmission.expire(last)

    assert [["a"], ["b"]] =
             rows("SELECT destination FROM notification_choice_sends ORDER BY destination")
  end

  test "sending a deferred action removes its ceiling from a silent sibling", c do
    silent = %{"recipient" => "support", "destination" => "b", "disposition" => "until_change"}

    defer = %{
      "recipient" => "ops",
      "destination" => "a",
      "disposition" => "defer",
      "seconds" => 60
    }

    options = [
      %{id: "delay", sends: [], omissions: [defer, silent]},
      %{id: "page", sends: [%{recipient: "ops", destination: "a"}], omissions: [silent]},
      %{id: "wait", sends: [], omissions: [silent]}
    ]

    first = reserve(c, "c", "CRIT", nil, 0, options)
    assert {:ok, :ok} = choose(first, "delay")
    next = reserve(c, "c", "CRIT", nil, 1, options)
    assert {:ok, :ok} = choose(next, "page")
    assert [[nil]] = rows("SELECT ceiling FROM notification_choice_scopes")
    last = reserve(c, "c", "CRIT", nil, 2, options)
    assert {:ok, :ok} = choose(last, "wait")
    assert [["a"]] = rows("SELECT destination FROM notification_choice_sends")

    assert [["a", "settled"], ["b", "waiting"]] =
             rows("SELECT destination,state FROM notification_omissions ORDER BY destination")
  end

  test "an elapsed destination does not force its silent sibling to fallback", c do
    option = %{
      id: "delay",
      sends: [],
      omissions: [
        %{"recipient" => "ops", "destination" => "a", "disposition" => "defer", "seconds" => 60},
        %{"recipient" => "support", "destination" => "b", "disposition" => "until_change"}
      ]
    }

    another = %{
      id: "wait",
      sends: [],
      omissions:
        Enum.map(
          option.omissions,
          &(&1 |> Map.delete("seconds") |> Map.put("disposition", "until_change"))
        )
    }

    options = [option, another]
    id = reserve(c, "c", "CRIT", nil, 0, options)
    assert {:ok, :ok} = choose(id, "delay")
    rows("UPDATE notification_omissions SET due_at=now() WHERE destination='a'")
    current = reserve(c, "c", "CRIT", nil, 1, options)

    assert [[^current, true]] =
             rows(
               "SELECT id,deadline>clock_timestamp() FROM notification_selections WHERE outcome IS NULL"
             )

    assert [[^id, "a"]] = rows("SELECT selection_id,destination FROM notification_choice_sends")
    assert {:ok, :ok} = choose(current, "wait")

    assert [["a", "expired"], ["b", "waiting"]] =
             rows("SELECT destination,state FROM notification_omissions ORDER BY destination")
  end

  test "a reassessment timing out at expiry cannot replace the original authority", %{
    event: event
  } do
    id = defer_page(event)
    stage(event, 1)
    [_, [later, 1, nil]] = decisions()
    rows("UPDATE notification_choice_scopes SET ceiling=now()")
    rows("UPDATE notification_omissions SET due_at=now()")
    rows("UPDATE notification_selections SET deadline=now() WHERE outcome IS NULL")
    assert {:ok, :ok} = Mondek.NotificationDispatch.release(later, "timeout", :due)
    assert [[^id]] = rows("SELECT selection_id FROM notification_choice_sends")
    assert {:ok, [page, _]} = NotificationQualification.stage(event)
    assert page.projection["choice_id"] == id
  end

  test "a replacement send survives reassessment without reopening its page", c do
    option = %{
      id: "email",
      sends: [%{recipient: "backup", destination: "mail"}],
      omissions: [
        %{"recipient" => "ops", "destination" => "a", "disposition" => "replaced"},
        %{
          "recipient" => "support",
          "destination" => "b",
          "disposition" => "defer",
          "seconds" => 60
        }
      ]
    }

    initial = reserve(c, "c", "CRIT", nil, 0, [option])
    assert {:ok, :ok} = choose(initial, "email")
    next = reserve(c, "c", "CRIT", nil, 1, [option])
    assert next != initial
    assert {:ok, :stale} = choose(next, nil)

    assert [[^next, "b"], [^initial, "mail"]] =
             rows(
               "SELECT selection_id,destination FROM notification_choice_sends ORDER BY destination"
             )

    assert next == reserve(c, "c", "CRIT", nil, 2, [option])
  end

  test "shared impact severity and individual impact variants come from eligible supporters", c do
    warn = Map.put(c, :pins, [%{"severity" => "WARN", "eligible" => true}])
    first = reserve(warn, "w", nil, "disk", 0, [])
    held = %{warn | pins: warn.pins ++ [%{"severity" => "CRIT", "eligible" => false}]}
    assert first == reserve(held, "held", nil, "disk", 0, [])
    crit = %{warn | pins: [%{"severity" => "CRIT", "eligible" => true}]}
    refute first == reserve(crit, "c", nil, "disk", 0, [])
    single = Map.put(c, :kind, :individual)
    original = reserve(single, "original", "CRIT", nil, 0, [])
    extra = Map.put(single, :pins, [%{"eligible" => true, "impact_key" => "disk"}])
    refute original == reserve(extra, "extra", "CRIT", nil, 0, [])
    assert original == reserve(single, "decrease", "CRIT", nil, 0, [])
  end

  test "a partially suppressed join inherits claims without a new evaluation", c do
    id = reserve(c, "first", "CRIT", nil, 0, [])
    partial = Map.put(c, :complete, false)
    reserve(partial, "join", "CRIT", nil, 1, [])
    assert :blocked == NotificationSelection.claims(c.event)[{"join", "ops", "a"}]
    assert [[^id, 0, nil]] = decisions()
  end

  test "a new impact on unchanged CRIT gets its own choice and budget", %{event: e} do
    assert {:ok, [_]} = stage(e, 0)
    [[id, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "silent")
    now = DateTime.add(at(), 1)
    time = Monitoring.iso(now)

    report =
      measurement("CRIT", 2, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)
      |> put_in(["results", Access.at(0), "impacts"], [
        %{"key" => "writes", "label" => "Writes blocked"}
      ])

    assert disposition(ingest(report, now)) == "current"

    [[next]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE event_id<>$1", [
        Ecto.UUID.dump!(e)
      ]).rows

    assert {:ok, [_]} = stage(next, 0)
    assert [[^id, 0, "silent"], [_, 0, nil]] = Enum.sort(decisions())

    assert [[nil, ["impact:writes", "severity"]]] =
             rows(
               "SELECT ceiling,impacts FROM notification_choice_scopes WHERE cardinality(impacts)=2"
             )
  end

  test "an eligible CRIT takes over the same event claim and fences a pending WARN", c do
    warn =
      Map.put(c, :pins, [
        %{"severity" => "WARN", "eligible" => true},
        %{"severity" => "CRIT", "eligible" => false}
      ])

    crit = %{warn | pins: [%{"severity" => "CRIT", "eligible" => true}]}

    for {fact, vote} <- [{"pending", nil}, {"omitted", "silent"}] do
      original = reserve(warn, fact, nil, fact, 0, [])
      if vote, do: assert({:ok, :ok} = choose(original, vote))
      current = reserve(crit, fact, nil, fact, 0, [])
      refute current == original
      assert {:ok, :stale} = choose(original, nil)
      assert {:ok, :ok} = choose(current, nil)
      assert current == NotificationSelection.claims(c.event)[{fact, "ops", "a"}]
    end
  end

  test "pending re-evaluations cannot renew the wait and a first defer uses its own eligibility",
       %{event: e} do
    for m <- 0..2, do: stage(e, m)
    assert [[1]] = rows("SELECT count(DISTINCT deadline) FROM notification_selections")
    [_, _, [id, 2, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "silent")
    rows("UPDATE notification_choice_scopes SET first_eligible=first_eligible-interval '1 hour'")
    stage(e, 3)
    [_, _, _, [last, 3, nil]] = decisions()
    assert {:ok, :ok} = choose(last, "later")

    assert [[true]] =
             rows(
               "SELECT ceiling=eligible+interval '60 seconds' FROM notification_choice_scopes s JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision"
             )
  end

  defp sample(health, t) do
    now = DateTime.add(at(), t)
    time = Monitoring.iso(now)

    r =
      measurement(health, t + 1, %{"evaluated_at" => time, "started_at" => time})
      |> put_in(["results", Access.at(0), "source_at"], time)

    assert disposition(ingest(r, now)) == "current"

    [[event]] =
      Repo.query!(
        "SELECT id::text FROM notification_events WHERE replay_key=$1 AND kind='individual'",
        [r["id"]]
      ).rows

    event
  end

  for mode <- ~w(observe notify suppress_repeats) do
    test "chosen actions respect native #{mode} repeat behavior" do
      mode = unquote(mode)
      :ok = Mondek.FlappingPolicy.save(mode, 0)
      for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "CRIT", else: "OK"), t)
      first = sample("CRIT", 4)
      assert {:ok, [_]} = stage(first, 0)
      [[id, 0, nil]] = decisions()
      assert {:ok, :ok} = choose(id, nil)
      assert {:ok, [a, b]} = stage(first, 0)

      for row <- [a, b] do
        assert {:ok, {_, attempt, _}} = NotificationQualification.admit(row.id)
        assert {:ok, _} = NotificationQualification.finish(attempt.id, :accepted)
      end

      sample("OK", 5)
      later = sample("CRIT", 6)
      assert {:ok, results} = stage(later, 0)

      if mode == "suppress_repeats" do
        assert results == []
      else
        assert [page, direct] = results
        refute page.id == a.id or direct.id == b.id
        assert [[2]] = rows("SELECT count(*) FROM notification_choice_obligations")
      end

      assert [[^id, 0, "fallback"]] = decisions()
    end
  end

  test "an unrelated policy edit does not abandon a permanent omission" do
    :ok = Mondek.FlappingPolicy.save("observe", 0)
    for t <- 1..3, do: sample(if(rem(t, 2) == 0, do: "CRIT", else: "OK"), t)
    first = sample("CRIT", 4)
    assert {:ok, [_]} = stage(first, 0)
    [[id, 0, nil]] = decisions()
    assert {:ok, :ok} = choose(id, "silent")
    sample("OK", 5)

    manifest =
      Mondek.NotificationPolicy.snapshot!(2).manifest |> put_in(["defaults", "warn"], "routine")

    {:ok, preview} = Mondek.NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 3} =
      Mondek.NotificationPolicy.install(manifest, preview.review_token, 2, "operator", live: true)

    later = sample("CRIT", 6)
    assert {:ok, [direct]} = stage(later, 0)
    assert direct.destination == "webhook:b"
    assert [[^id, 0, "silent"]] = decisions()
  end

  test "a decrease inherits the covering choice ahead of an abandoned warning", c do
    warn = Map.put(c, :pins, [%{"severity" => "WARN", "eligible" => true}])
    crit = %{warn | pins: [%{"severity" => "CRIT", "eligible" => true}]}

    for {fact, vote} <- [{"pending", nil}, {"omitted", "silent"}] do
      original = reserve(warn, fact, nil, fact, 0, [])
      current = reserve(crit, fact, nil, fact, 0, [])
      refute current == original
      if vote, do: assert({:ok, :ok} = choose(current, vote))
      assert current == reserve(warn, fact <> "-later", nil, fact, 0, [])
      assert :blocked == NotificationSelection.claims(c.event)[{fact <> "-later", "ops", "a"}]
    end
  end

  test "a partial join cannot inherit an abandoned choice with no deadline", c do
    original = reserve(c, "before", "WARN", nil, 0, [])
    reserve(Map.put(c, :partition, "other"), "before", "WARN", nil, 0, [])
    assert {:ok, :stale} = choose(original, nil)
    reserve(Map.put(c, :complete, false), "partial", "WARN", nil, 0, [])
    refute Map.has_key?(NotificationSelection.claims(c.event), {"partial", "ops", "a"})
  end
end
