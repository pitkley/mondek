# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProviderTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationPartitions, NotificationProject, NotificationProvider}
  @now ~U[2026-12-14 10:00:00.000000Z]
  @deadline DateTime.add(@now, 2)
  @example Path.expand("../../../examples/notification-urgency/choices.json", __DIR__)

  setup do
    m = File.read!(@example) |> Jason.decode!() |> Map.fetch!("manifest")
    project = NotificationProject.compile_preview!(m)
    selector = hd(hd(m["choice_groups"])["selectable"])["match"] |> Map.put("output_key", "age")

    pins =
      for id <- ~w(alpha beta) do
        %{
          "id" => "output:" <> id,
          "selector" => selector,
          "eligible" => true,
          "incident_id" => "private-" <> id,
          "context_generation" => 1,
          "context_fingerprint" => "schema-" <> id
        }
      end

    fact = %{"id" => "private-fact", "severity" => "CRIT", "supporters" => pins}

    set = %{
      kind: :condition,
      episode_id: "private-case",
      event_ids: ["private-event"],
      facts: [fact]
    }

    [plan] =
      plans =
      NotificationPartitions.plan(5, project, project, [set], MapSet.new(project.selected))

    [menu] = plan.decisions

    mappings =
      for id <- ~w(alpha beta),
          into: %{},
          do:
            {"schema-" <> id,
             %{
               key: "private-key",
               values: %{("local-" <> id) => "verified", "lost" => "unavailable"}
             }}

    profile = %{
      provider_id: "private-provider",
      roles: %{
        {"ops", "pager", "immediate"} => "page_owner",
        {"backup", "mail", "routine"} => "email_backup"
      },
      reasons: ~w(redundancy_available uncertain urgent),
      context: %{"restore_point" => %{required: true, mappings: mappings}}
    }

    contributions =
      for id <- ~w(alpha beta),
          into: %{},
          do:
            {"private-" <> id,
             %{
               status: "open",
               health: "CRIT",
               impacts: [],
               retired: false,
               generation: 1,
               stream_id: id
             }}

    rows =
      for id <- ~w(alpha beta),
          into: %{},
          do:
            {{id, "private-key"},
             %{
               generation: 1,
               schema_fingerprint: "schema-" <> id,
               value: "local-" <> id,
               expires_at: @deadline
             }}

    %{
      plans: plans,
      menu: menu,
      profile: profile,
      permissions: permissions(menu, profile),
      evidence: %{contributions: contributions, rows: rows}
    }
  end

  defp permissions(menu, profile) do
    review = NotificationProvider.review(menu, profile)

    allowed =
      MapSet.new([review.permission, :health, :requested_urgency, {:context, "restore_point"}])

    %{provider: allowed, audiences: Map.new(review.audiences, &{&1, allowed})}
  end

  defp prepare(ctx),
    do:
      NotificationProvider.prepare(
        ctx.menu,
        ctx.profile,
        ctx.permissions,
        ctx.evidence,
        @now,
        @deadline
      )

  defp response(req),
    do: %{
      "version" => 1,
      "request_id" => req["request_id"],
      "choice" => Enum.at(req["outcomes"], 1)["handle"],
      "reason" => "redundancy_available"
    }

  test "only alternatives matching reviewed projected facts receive reply handles", ctx do
    rules = %{
      "restore" => %{
        "wait" => %{"health" => "CRIT", "restore_point" => "verified"},
        "email" => %{"health" => "WARN"}
      }
    }

    profile = Map.put(ctx.profile, :requirements, rules)
    assert {:fallback, :not_permitted} = prepare(%{ctx | profile: profile})
    ctx = %{ctx | profile: profile, permissions: permissions(ctx.menu, profile)}
    assert {:ok, bytes, binding} = prepare(ctx)
    req = Jason.decode!(bytes)
    assert [_, %{"send" => [], "omit" => [%{"until" => until}]}] = req["outcomes"]
    assert String.ends_with?(until, "Z")
    assert map_size(binding.choices) == 2
    {_, adapter} = Mondek.OpenAIDecisions.prepare(bytes, "Choose only from offered actions")

    out_of_range =
      Jason.encode!(%{
        model: "gpt-6-luna",
        answers: [
          %{type: "choice", name: "action", choice: "option_2"},
          %{type: "choice", name: "reason", choice: "urgent"}
        ]
      })

    assert :error = Mondek.OpenAIDecisions.translate(out_of_range, adapter)
    [{fact, info, [a, b]}] = ctx.menu.support
    mixed = put_in(ctx.menu.support, [{fact, info, [a, Map.put(b, "severity", "WARN")]}])
    mixed = put_in(mixed.evidence.contributions[b["incident_id"]].health, "WARN")
    assert {:fallback, :not_permitted} = prepare(mixed)

    assert {:ok, votes, _, _} =
             NotificationProvider.reply(binding, Jason.encode!(response(req)), @now)

    assert votes[ctx.menu.key] == "wait"
    invalid = Map.put(response(req), "choice", "email")

    assert {:fallback, :invalid_reply} =
             NotificationProvider.reply(binding, Jason.encode!(invalid), @now)

    denied = update_in(ctx.permissions.audiences["backup"], &MapSet.delete(&1, :health))
    assert {:fallback, :ineligible} = prepare(denied)
    merged = Map.put(ctx.menu, :group_ids, ["restore", "alias"])

    assert {:fallback, :ineligible} =
             prepare(%{ctx | menu: merged, permissions: permissions(merged, profile)})

    changed = put_in(ctx.profile.requirements["restore"]["wait"]["health"], "WARN")

    assert {:fallback, :ineligible} =
             prepare(%{changed | permissions: permissions(ctx.menu, changed.profile)})
  end

  test "real choice menu emits only reviewed codes and binds one random outcome", ctx do
    assert {:ok, bytes, binding} = prepare(ctx)
    req = Jason.decode!(bytes)

    assert req["facts"] == %{
             "health" => "CRIT",
             "requested_urgency" => "immediate",
             "restore_point" => "verified"
           }

    assert req["purpose"] == "notification"
    assert req["version"] == 1
    assert req["expires_at"] == DateTime.to_iso8601(@deadline)
    assert [base, email, wait, silent] = req["outcomes"]
    assert base["handle"] == req["fallback"]
    assert base["send"] == ["page_owner"]
    assert email["send"] == ["email_backup"]
    assert wait["omit"] == [%{"action" => "page_owner", "until" => "2026-12-14T10:30:00.000000Z"}]
    assert silent["omit"] == [%{"action" => "page_owner", "until" => "material_change"}]

    for private <-
          ~w(private alpha beta schema local- pager operations backups 9dc1b64b ops inbox),
        do: refute(bytes =~ private)

    reply = Jason.encode!(response(req))

    assert {:ok, votes, "redundancy_available", _} =
             NotificationProvider.reply(binding, reply, @now)

    assert [%{sends: [%{destination: "mail"}]}] = NotificationPartitions.resolve(ctx.plans, votes)
    {:ok, next, other} = prepare(ctx)
    refute binding.id == other.id
    refute Jason.decode!(next)["fallback"] == req["fallback"]
    assert {:fallback, _} = NotificationProvider.reply(other, reply, @now)

    assert {:fallback, _} =
             NotificationProvider.reply(
               other,
               Jason.encode!(Map.put(response(req), "request_id", other.id)),
               @now
             )
  end

  test "strict reply rejects duplicate keys, extra text, private IDs, coercion and late or oversized replies",
       ctx do
    {:ok, bytes, binding} = prepare(ctx)
    req = Jason.decode!(bytes)
    r = response(req)
    valid = Jason.encode!(r)

    assert {:fallback, :abstained} =
             NotificationProvider.reply(
               binding,
               Jason.encode!(%{r | "choice" => "abstain"}),
               @now
             )

    assert {:fallback, _} = NotificationProvider.reply(binding, valid, @deadline)

    bad = [
      Map.delete(r, "reason"),
      Map.put(r, "extra", "private"),
      %{r | "reason" => "secret"},
      %{r | "version" => 1.0},
      %{r | "choice" => "email"},
      %{r | "choice" => [r["choice"]]},
      %{r | "request_id" => "wrong"}
    ]

    for body <-
          Enum.map(bad, &Jason.encode!/1) ++
            [
              <<255>>,
              valid <> "x",
              String.pad_trailing(valid, 1025),
              String.replace_prefix(valid, "{", "{\"version\":1,")
            ] do
      assert {:fallback, :invalid_reply} = NotificationProvider.reply(binding, body, @now)
    end
  end

  test "permission intersection includes the team silent in fallback and the exact menu", ctx do
    for path <- [[:provider], [:audiences, "ops"], [:audiences, "backup"]] do
      drop = fn token -> update_in(ctx.permissions, path, &MapSet.delete(&1, token)) end
      assert {:fallback, _} = prepare(%{ctx | permissions: drop.({:context, "restore_point"})})

      assert {:fallback, _} =
               prepare(%{
                 ctx
                 | permissions:
                     drop.(NotificationProvider.review(ctx.menu, ctx.profile).permission)
               })

      {:ok, bytes, _} = prepare(%{ctx | permissions: drop.(:health)})
      refute Map.has_key?(Jason.decode!(bytes)["facts"], "health")
      {:ok, bytes, _} = prepare(%{ctx | permissions: drop.(:requested_urgency)})
      refute Map.has_key?(Jason.decode!(bytes)["facts"], "requested_urgency")
    end

    assert {:fallback, _} = prepare(put_in(ctx, [:profile, :provider_id], "another"))
    assert {:fallback, _} = prepare(put_in(ctx, [:profile, :reasons], ["urgent"]))

    assert {:fallback, _} =
             prepare(
               put_in(ctx, [:profile, :roles, {"ops", "pager", "immediate"}], "https://private")
             )

    assert {:fallback, _} =
             prepare(
               put_in(
                 ctx,
                 [
                   :profile,
                   :context,
                   "restore_point",
                   :mappings,
                   "schema-alpha",
                   :values,
                   "local-alpha"
                 ],
                 "private"
               )
             )
  end

  test "required evidence must agree through the deadline, optional absence reveals no source details",
       ctx do
    key = {"beta", "private-key"}

    for e <- [
          put_in(ctx.evidence, [:rows, key, :value], "lost"),
          put_in(ctx.evidence, [:rows, key, :value], "private"),
          put_in(
            ctx.evidence,
            [:rows, key, :expires_at],
            DateTime.add(@deadline, -1, :microsecond)
          ),
          put_in(ctx.evidence, [:contributions, "private-beta", :generation], 2),
          update_in(ctx.evidence, [:rows], &Map.delete(&1, key))
        ] do
      assert {:fallback, _} = prepare(%{ctx | evidence: e})
      optional = put_in(ctx.profile, [:context, "restore_point", :required], false)

      {:ok, bytes, _} =
        prepare(%{
          ctx
          | profile: optional,
            permissions: permissions(ctx.menu, optional),
            evidence: e
        })

      refute Map.has_key?(Jason.decode!(bytes)["facts"], "restore_point")
    end
  end

  test "earliest finite omission shortens the reply window", ctx do
    menu = put_in(ctx.menu, [:alternatives, Access.at(1), :omissions, Access.at(0), "seconds"], 1)
    assert {:fallback, _} = prepare(%{ctx | menu: menu})

    {:ok, bytes, binding} =
      prepare(%{ctx | menu: menu, permissions: permissions(menu, ctx.profile)})

    assert binding.deadline == DateTime.add(@now, 1)
    reply = Jason.encode!(response(Jason.decode!(bytes)))
    assert {:fallback, _} = NotificationProvider.reply(binding, reply, binding.deadline)

    assert {:ok, _, _, _} =
             NotificationProvider.reply(
               binding,
               reply,
               DateTime.add(binding.deadline, -1, :microsecond)
             )
  end

  test "private preview shows only declared consecutive changes, including unmapped values" do
    schema = %{
      "backup" => %{
        "values" => ~w(ok late gone),
        "transitions" => [~w(ok late), ~w(late gone)],
        "max_age_seconds" => 60
      }
    }

    preview =
      Mondek.NotificationProviderFacts.preview(schema, "backup", "restore_point", %{
        "ok" => "verified",
        "gone" => "unavailable"
      })

    assert preview.transitions == [
             %{source: ~w(ok late), mapped: ["verified", nil]},
             %{source: ~w(late gone), mapped: [nil, "unavailable"]}
           ]

    assert Map.has_key?(preview.mappings, Mondek.ContextEvidence.fingerprint(schema))
  end

  test "menu alone can be approved without any optional facts", ctx do
    profile = put_in(ctx.profile, [:context, "restore_point", :required], false)
    grant = NotificationProvider.review(ctx.menu, profile).permission
    permissions = %{permissions(ctx.menu, profile) | provider: MapSet.new([grant])}
    {:ok, bytes, binding} = prepare(%{ctx | profile: profile, permissions: permissions})
    req = Jason.decode!(bytes)
    assert req["facts"] == %{}
    reply = Jason.encode!(%{response(req) | "choice" => req["fallback"]})
    assert {:ok, votes, _, []} = NotificationProvider.reply(binding, reply, @now)
    assert votes == %{ctx.menu.key => "fallback"}
  end

  test "only measured recoveries leave the reduction, and the last recovery ends eligibility",
       ctx do
    closed = %{status: "closed", closure_reason: "measured_recovery"}

    partial =
      ctx
      |> put_in([:evidence, :contributions, "private-beta"], closed)
      |> update_in([:evidence, :rows], &Map.delete(&1, {"beta", "private-key"}))

    assert {:ok, body, _} = prepare(partial)
    assert Jason.decode!(body)["facts"]["restore_point"] == "verified"

    assert {:fallback, _} =
             prepare(
               put_in(
                 partial,
                 [:evidence, :contributions, "private-beta", :closure_reason],
                 "retired"
               )
             )

    assert {:fallback, _} =
             prepare(put_in(partial, [:evidence, :contributions, "private-alpha"], closed))
  end

  test "current support is evaluated independently per shared fact", ctx do
    partial = put_in(ctx, [:evidence, :contributions, "private-beta", :health], "WARN")
    assert {:fallback, _} = prepare(partial)

    assert {:fallback, _} =
             prepare(
               update_in(
                 ctx,
                 [:evidence, :contributions, "private-beta"],
                 &Map.delete(&1, :health)
               )
             )

    profile = put_in(ctx.profile, [:context, "restore_point", :required], false)
    optional = %{partial | profile: profile, permissions: permissions(ctx.menu, profile)}
    assert {:fallback, _} = prepare(optional)

    assert {:fallback, _} =
             prepare(
               put_in(optional, [:evidence, :contributions, "private-alpha", :health], "WARN")
             )

    [{_, fact, pins}] = ctx.menu.support
    impact = {"impact", Map.put(fact, "impact_key", "offline"), pins}
    dropped = put_in(ctx, [:menu, :support], [impact])
    assert {:fallback, _} = prepare(dropped)
    both = put_in(ctx, [:menu, :support], [impact | ctx.menu.support])

    supported =
      update_in(both, [:evidence, :contributions], fn contributions ->
        Map.new(contributions, fn {id, c} -> {id, %{c | impacts: [%{"key" => "offline"}]}} end)
      end)

    assert {:ok, _, _} = prepare(supported)

    assert {:fallback, _} =
             prepare(put_in(supported, [:evidence, :contributions, "private-beta", :impacts], []))

    assert {:fallback, _} =
             prepare(
               update_in(
                 supported,
                 [:evidence, :contributions, "private-beta"],
                 &Map.delete(&1, :impacts)
               )
             )
  end

  test "a reply preserves the exact end of the offered deferral", ctx do
    {:ok, bytes, binding} = prepare(ctx)
    req = Jason.decode!(bytes)
    wait = Enum.at(req["outcomes"], 2)
    reply = Jason.encode!(%{response(req) | "choice" => wait["handle"]})

    assert {:ok, _, _, [%{until: until}]} =
             NotificationProvider.reply(binding, reply, DateTime.add(@now, 1))

    assert until == hd(wait["omit"])["until"]
  end

  test "malformed maps fail closed", ctx do
    assert {:fallback, _} = prepare(put_in(ctx, [:profile, :roles], nil))
    assert {:fallback, _} = prepare(put_in(ctx, [:permissions, :audiences], nil))
  end

  test "individual and shared impact menus reject changed or missing health even with no facts requested",
       ctx do
    {{gen, _, episode, events}, group, hash} = ctx.menu.key
    [{id, _, [pin | _]}] = ctx.menu.support

    for kind <- [:condition, :individual],
        {pinned, changed} <- [{"CRIT", "WARN"}, {"WARN", "CRIT"}] do
      fact =
        if kind == :condition, do: %{"impact_key" => "offline"}, else: %{"severity" => pinned}

      menu = %{
        ctx.menu
        | key: {{gen, kind, episode, events}, group, hash},
          support: [{id, fact, [Map.put(pin, "severity", pinned)]}]
      }

      profile = %{ctx.profile | context: %{}}

      grants = %{
        permissions(menu, profile)
        | provider: MapSet.new([NotificationProvider.review(menu, profile).permission])
      }

      path = [:evidence, :contributions, pin["incident_id"]]

      same =
        update_in(
          %{ctx | menu: menu, profile: profile, permissions: grants},
          path,
          &%{&1 | health: pinned, impacts: [%{"key" => "offline"}]}
        )

      assert {:ok, _, _} = prepare(same)
      assert {:fallback, _} = prepare(put_in(same, path ++ [:health], changed))
      assert {:fallback, _} = prepare(update_in(same, path, &Map.delete(&1, :health)))
    end
  end
end
