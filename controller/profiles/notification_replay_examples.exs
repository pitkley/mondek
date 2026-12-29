# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_replay.exs", __DIR__)

defmodule Mondek.NotificationReplayExamples do
  alias Mondek.{
    NotificationReplay,
    NotificationProject,
    NotificationPartitions,
    NotificationProvider,
    NotificationProviderFacts
  }

  @now ~U[2026-12-14 10:00:00Z]
  @page [{"ops", "pager", "failure"}]
  @schema %{
    "copy" => %{
      "values" => ~w(ok lost),
      "transitions" => [~w(ok lost)],
      "max_age_seconds" => 3600
    }
  }

  def fixtures do
    m =
      Path.expand("../../examples/notification-urgency/choices.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("manifest")
      |> put_in(["defaults", "warn"], "immediate")

    project = NotificationProject.compile_preview!(m)
    selector = hd(hd(m["choice_groups"])["selectable"])["match"] |> Map.put("output_key", "age")

    %{mappings: mappings} =
      NotificationProviderFacts.preview(@schema, "copy", "restore_point", %{
        "ok" => "verified",
        "lost" => "unavailable"
      })

    [fp] = Map.keys(mappings)

    profile = %{
      provider_id: "local",
      roles: %{
        {"ops", "pager", "immediate"} => "page_owner",
        {"backup", "mail", "routine"} => "email_backup"
      },
      reasons: ~w(urgent uncertain redundancy_available maintenance_expected),
      context: %{"restore_point" => %{required: true, mappings: mappings}}
    }

    pin = %{
      "id" => "output:a",
      "selector" => selector,
      "eligible" => true,
      "incident_id" => "a",
      "context_generation" => 1,
      "context_fingerprint" => fp
    }

    crit = %{"id" => "failure", "severity" => "CRIT", "supporters" => [pin]}
    event = %{kind: :individual, episode_id: "backup", event_ids: ["start"], facts: [crit]}

    [%{decisions: [menu]}] =
      NotificationPartitions.plan(1, project, project, [event], MapSet.new(project.selected))

    token = NotificationProvider.review(menu, profile).permission
    allowed = MapSet.new([token, :health, :requested_urgency, {:context, "restore_point"}])
    permissions = %{provider: allowed, audiences: %{"ops" => allowed, "backup" => allowed}}

    evidence = %{
      contributions: %{
        "a" => %{status: "open", retired: false, generation: 1, stream_id: "a", health: "CRIT"}
      },
      rows: %{
        {"a", "copy"} => %{
          generation: 1,
          schema_fingerprint: fp,
          value: "ok",
          expires_at: DateTime.add(@now, 900)
        }
      }
    }

    base = %{
      name: :backup,
      at: @now,
      event: event,
      profile: profile,
      permissions: permissions,
      evidence: evidence,
      delay_ms: 10,
      failed: [],
      required_pages: [],
      scripts: %{["failure"] => :email}
    }

    urgent =
      %{base | name: :urgent_warning, required_pages: @page, scripts: %{["failure"] => :page}}
      |> put_in([:event, :facts, Access.at(0), "severity"], "WARN")
      |> put_in([:evidence, :contributions, "a", :health], "WARN")

    restricted =
      Map.merge(pin, %{"id" => "output:b", "incident_id" => "b", "denied" => ["backup"]})

    private = %{crit | "id" => "private", "supporters" => [restricted]}
    # If the restricted supporter enters the reduction it will disagree.
    mixed_evidence =
      evidence
      |> put_in([:contributions, "b"], %{evidence.contributions["a"] | stream_id: "b"})
      |> put_in([:rows, {"b", "copy"}], %{evidence.rows[{"a", "copy"}] | value: "lost"})

    mixed = %{
      base
      | name: :mixed,
        evidence: mixed_evidence,
        required_pages: [{"ops", "pager", "private"}],
        event: %{event | kind: :condition, episode_id: "mixed", facts: [crit, private]}
    }

    blocked =
      put_in(
        %{base | name: :disjoint, required_pages: @page},
        [:permissions, :audiences, "backup"],
        MapSet.delete(allowed, token)
      )

    services =
      for i <- 1..12 do
        id = "service_#{i}"

        %{
          crit
          | "id" => id,
            "supporters" => [%{pin | "id" => "output:" <> id, "incident_id" => id}]
        }
      end

    reboot = %{
      base
      | name: :reboot,
        event: %{event | kind: :condition, episode_id: "host", facts: services},
        scripts: %{Enum.sort(Enum.map(services, & &1["id"])) => :silence},
        evidence: %{
          contributions:
            Map.new(services, fn %{"id" => id} ->
              {id, %{evidence.contributions["a"] | stream_id: id}}
            end),
          rows:
            Map.new(services, fn %{"id" => id} -> {{id, "copy"}, evidence.rows[{"a", "copy"}]} end)
        }
    }

    flap = %{
      base
      | name: :flap_start,
        event: %{event | episode_id: "flap"},
        scripts: %{["failure"] => :defer}
    }

    held = put_in(crit, ["supporters", Access.at(0), "eligible"], false)

    examples = [
      base,
      reboot,
      urgent,
      mixed,
      blocked,
      %{base | name: :failed_email, failed: ["mail"]},
      %{base | name: :late, delay_ms: 2000},
      %{base | name: :invalid, scripts: %{["failure"] => :invalid}},
      %{base | name: :abstain, scripts: %{}},
      flap,
      %{
        flap
        | name: :temporary_ok,
          at: DateTime.add(@now, 400),
          event: %{flap.event | event_ids: ["ok"], facts: []}
      },
      %{
        flap
        | name: :suppressed_return,
          at: DateTime.add(@now, 420),
          event: %{flap.event | event_ids: ["return"], facts: [held]}
      },
      %{
        flap
        | name: :expired,
          at: DateTime.add(@now, 900),
          required_pages: @page,
          event: %{flap.event | event_ids: ["expiry"]}
      }
    ]

    examples =
      for f <- examples do
        scripts = Map.new(f.scripts, fn {ids, script} -> {{["restore"], ids}, script} end)
        Map.merge(f, %{scripts: scripts, disclosures: approved(f)})
      end

    independent(m, examples, mixed_evidence)
  end

  defp independent(m, [base | _] = examples, evidence) do
    [page] = m["routes"]
    [ops, _] = m["mappings"]

    owner = %{
      "id" => "audit",
      "destinations" => ["audit"],
      "fallback" => "audit",
      "interrupting" => ["audit"]
    }

    route = %{page | "id" => "outside", "recipient" => "audit", "destinations" => ["audit"]}

    grant =
      %{ops | "recipient" => "audit", "id" => "auditor"}
      |> put_in(["match", "source_id"], "other")

    quiet = %{
      "id" => "quiet",
      "sends" => [],
      "omissions" => [
        %{"recipient" => "audit", "destination" => "audit", "disposition" => "until_change"}
      ]
    }

    audit = %{"id" => "audit-choice", "routes" => ["outside"], "alternatives" => [quiet]}

    m = %{
      m
      | "recipients" => [owner | m["recipients"]],
        "routes" => [page, route],
        "mappings" => [grant | m["mappings"]],
        "choice_groups" => [audit | m["choice_groups"]]
    }

    [fact] = base.event.facts
    [pin] = fact["supporters"]

    second =
      %{pin | "id" => "output:b", "incident_id" => "b"}
      |> put_in(["selector", "source_id"], "other")

    event = %{
      base.event
      | kind: :condition,
        episode_id: "teams",
        facts: [%{fact | "supporters" => [pin, second]}]
    }

    profile = put_in(base.profile, [:roles, {"audit", "audit", "immediate"}], "page_secondary")
    project = NotificationProject.compile_preview!(m)

    [plan] =
      NotificationPartitions.plan(1, project, project, [event], MapSet.new(project.selected))

    menu = Enum.find(plan.decisions, &(&1.group_ids == ["audit-choice"]))
    token = NotificationProvider.review(menu, profile).permission
    allowed = MapSet.new([token, {:context, "restore_point"}])

    permissions =
      base.permissions
      |> put_in([:audiences, "audit"], allowed)
      |> update_in([:provider], &MapSet.put(&1, token))

    key = {["audit-choice"], ["failure"]}

    audit_request = %{
      base.disclosures[{["restore"], ["failure"]}]
      | "facts" => %{"restore_point" => "unavailable"},
        "outcomes" => [
          %{"send" => ["page_secondary"], "omit" => []},
          %{
            "send" => [],
            "omit" => [%{"action" => "page_secondary", "until" => "material_change"}]
          }
        ]
    }

    both = %{
      base
      | name: :independent,
        profile: profile,
        event: event,
        permissions: permissions,
        evidence: evidence,
        scripts: Map.put(base.scripts, key, :silence),
        disclosures: Map.put(base.disclosures, key, audit_request)
    }

    denied =
      %{
        both
        | name: :audit_denied,
          disclosures: base.disclosures,
          required_pages: [{"audit", "audit", "failure"}]
      }
      |> put_in([:permissions, :audiences, "audit"], MapSet.new())

    {m, examples ++ [both, denied]}
  end

  defp approved(%{name: name})
       when name in [:temporary_ok, :suppressed_return, :disjoint, :expired], do: %{}

  defp approved(f) do
    ids =
      if f.name == :reboot, do: Enum.sort(for n <- 1..12, do: "service_#{n}"), else: ["failure"]

    health = if f.name == :urgent_warning, do: "WARN", else: "CRIT"
    omit = fn until -> [%{"action" => "page_owner", "until" => until}] end

    %{
      {["restore"], ids} => %{
        "version" => 1,
        "purpose" => "notification",
        "expires_at" => "2026-12-14T10:00:02Z",
        "facts" => %{
          "health" => health,
          "requested_urgency" => "immediate",
          "restore_point" => "verified"
        },
        "reason_codes" => ~w(urgent uncertain redundancy_available maintenance_expected),
        "outcomes" => [
          %{"send" => ["page_owner"], "omit" => []},
          %{"send" => ["email_backup"], "omit" => omit.("material_change")},
          %{"send" => [], "omit" => omit.("2026-12-14T10:30:00Z")},
          %{"send" => [], "omit" => omit.("material_change")}
        ]
      }
    }
  end

  def report do
    {m, examples} = fixtures()
    NotificationReplay.run(m, examples)
  end
end
