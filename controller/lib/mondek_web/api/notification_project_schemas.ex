# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.NotificationProjectSchemas do
  @moduledoc false
  alias MondekWeb.API.Schemas, as: S

  defp block_selector do
    keys = ~w(runner_id source_id check_key output_key)a
    output = S.record(Map.new(keys, &{&1, S.string()}), keys)
    %OpenApiSpex.Schema{oneOf: [output, S.string()]}
  end

  def manifest do
    names = S.array(S.string())

    recipient =
      S.record(
        %{id: S.string(), destinations: names, fallback: S.string(), interrupting: names},
        ~w(id destinations fallback)a
      )

    operator =
      S.record(%{recipient: S.string(), destination: S.string()}, [:recipient, :destination])

    mapping = %{id: S.string(), recipient: S.string(), match: S.object()}

    host_keys = ~w(environment target_kind target_key host)a
    host = S.record(Map.new(host_keys, &{&1, S.string()}), host_keys)
    batch = S.record(%{window_seconds: %{S.integer() | minimum: 1, maximum: 300}})

    route =
      Map.merge(mapping, %{
        priority: S.integer(),
        destinations: names,
        protected: S.boolean(),
        batch: batch
      })

    S.record(
      %{
        version: %{S.integer() | enum: [1]},
        defaults: S.object(),
        overrides: S.array(S.object()),
        loss_overrides: S.array(S.object()),
        recipients: S.array(recipient),
        operator: operator,
        batch_hosts: %{S.array(host) | maxItems: 5000},
        intentional_blocks: S.array(block_selector()),
        mappings: S.array(S.record(mapping, [:id, :recipient, :match])),
        routes: S.array(S.record(route, ~w(id recipient priority match destinations)a))
      },
      ~w(version recipients operator mappings routes)a
    )
  end

  def project_manifest(mode) do
    baseline = manifest()

    selectable =
      S.record(
        %{id: S.string(), recipient: S.string(), match: S.object()},
        ~w(id recipient match)a
      )

    send =
      S.record(
        %{recipient: S.string(), destination: S.string(), urgency: S.enum(~w(routine immediate))},
        ~w(recipient destination urgency)a
      )

    group =
      S.record(
        %{
          id: S.string(),
          provider: S.string(),
          routes: %{S.array(S.string()) | minItems: 1, maxItems: 16, uniqueItems: true},
          selectable: %{S.array(selectable) | maxItems: 15},
          alternatives: alternatives(send)
        },
        if(mode == :apply,
          do: ~w(id routes alternatives provider)a,
          else: ~w(id routes alternatives)a
        )
      )

    properties =
      Map.merge(baseline.properties, %{
        version: %{S.integer() | enum: [2]},
        choice_groups: %{S.array(group) | minItems: 1, maxItems: 16}
      })

    delegated = S.record(properties, [:choice_groups | baseline.required])
    %OpenApiSpex.Schema{oneOf: [baseline, delegated]}
  end

  defp alternatives(send) do
    omission = %{recipient: S.string(), destination: S.string()}
    keys = ~w(recipient destination disposition)a

    permanent =
      S.record(Map.put(omission, :disposition, S.enum(~w(replaced until_change))), keys)

    deferred =
      S.record(
        Map.merge(omission, %{
          disposition: S.enum(["defer"]),
          seconds: %{S.integer() | minimum: 1, maximum: 86_400}
        }),
        [:seconds | keys]
      )

    alternative =
      S.record(
        %{
          id: S.string(),
          sends: %{S.array(send) | maxItems: 16},
          omissions: %{S.array(%OpenApiSpex.Schema{oneOf: [permanent, deferred]}) | maxItems: 16}
        },
        ~w(id sends omissions)a
      )

    %{S.array(alternative) | maxItems: 15}
  end

  defp provider do
    field =
      S.record(%{
        code: S.string(),
        required: S.boolean(),
        approved: S.boolean(),
        release_on: S.array(S.array(S.string())),
        mapped: S.boolean(),
        complete: S.boolean(),
        unknown: S.enum(~w(fallback omit))
      })

    omit =
      S.record(%{
        action: S.string(),
        until: %OpenApiSpex.Schema{oneOf: [S.integer(), S.enum(["material_change", "replaced"])]}
      })

    outcome = S.record(%{send: S.array(S.string()), omit: S.array(omit)})

    S.record(%{
      id: S.string(),
      requirements: S.object(),
      protocol: S.enum(~w(mondek_v1 openai_decisions)),
      transport_timeout_ms: S.integer(),
      max_decision_ms: S.integer(),
      status: S.enum(~w(fallback_required_input conditional)),
      inputs: S.array(S.string()),
      audiences: S.array(S.string()),
      context: S.array(field),
      reasons: S.array(S.string()),
      outcomes: S.array(outcome)
    })
  end

  defp choice_group do
    send =
      S.record(
        %{
          recipient: S.string(),
          destination: S.string(),
          requested_urgency: S.enum(~w(immediate routine)),
          urgency: S.enum(~w(immediate routine)),
          protected: S.boolean(),
          exact_case_eligible: S.boolean(),
          batch_window_seconds: S.nullable(S.integer()),
          receiver_text: S.string()
        },
        ~w(recipient destination requested_urgency urgency protected exact_case_eligible batch_window_seconds receiver_text)a
      )

    S.record(
      %{
        id: S.string(),
        provider: provider(),
        severity: S.enum(~w(WARN CRIT)),
        impact_key: S.nullable(S.string()),
        selectable: S.array(S.string()),
        fallback: S.array(send),
        alternatives: alternatives(send),
        decision_required: S.boolean(),
        status: S.enum(~w(ready fallback)),
        reason: S.nullable(S.string())
      },
      ~w(id severity impact_key selectable fallback alternatives decision_required status reason)a
    )
  end

  def request do
    S.record(
      %{
        manifest: project_manifest(:preview),
        page: S.integer(),
        work_page: S.integer(),
        review_token: S.string()
      },
      [:manifest]
    )
  end

  def response do
    names = S.array(S.string())
    string = S.nullable(S.string())
    revision = S.nullable(S.integer())

    rule =
      S.record(%{
        id: S.string(),
        type: S.string(),
        selector: S.object(),
        recipient: string,
        status: S.string()
      })

    preference =
      S.record(%{
        urgency: S.string(),
        origin: S.string(),
        rule_id: S.string(),
        priority: S.integer()
      })

    path =
      S.record(%{
        bypass: string,
        renderer: S.string(),
        byte_limit: S.nullable(S.integer()),
        retry_may_not_fit: S.boolean()
      })

    batch =
      S.record(%{
        rule: S.string(),
        host: string,
        environment: string,
        window_seconds: S.integer(),
        paths: %{S.object() | additionalProperties: path},
        bypass: string,
        interval_exceeds_window: S.boolean()
      })

    action =
      S.record(%{
        recipient: S.string(),
        severity: string,
        impact_key: string,
        evidence_scope: string,
        hypothetical_impact: S.boolean(),
        preference: preference,
        status: S.string(),
        reason: string,
        conflicts: names,
        destinations: names,
        rule_id: string,
        protected: S.boolean(),
        held_destinations: names,
        recovery_if_attempted: names,
        batch: batch,
        exact_case_eligible: S.boolean()
      })

    declarations = S.record(%{check: S.ref("SourceUrgency"), output: S.ref("SourceUrgency")})

    row =
      S.record(%{
        choice_groups: S.array(choice_group()),
        context_validity:
          S.array(
            S.record(
              %{key: S.string(), status: S.enum(~w(current unknown)), expires_at: S.time()},
              [:key, :status, :expires_at]
            )
          ),
        source_urgency:
          S.record(
            %{
              authorized_generation: S.nullable(S.integer()),
              desired_generation: S.integer(),
              pending: S.boolean(),
              current: declarations,
              desired: declarations
            },
            ~w(authorized_generation desired_generation pending current desired)a
          ),
        interval_seconds: S.nullable(S.number()),
        shared_target: S.boolean(),
        scope: S.string(),
        block_selector: block_selector(),
        selector: S.object(),
        status: S.string(),
        open: S.nullable(S.object()),
        reason: string,
        mapping_ids: names,
        warnings: names,
        excluded_recipients: names,
        missed_immediate: S.integer(),
        actions: S.array(action)
      })

    S.record(
      %{
        status: S.string(),
        batching:
          S.record(%{
            live_apply: S.boolean(),
            unmapped_targets: S.integer(),
            unused_mappings: S.integer(),
            warnings: names
          }),
        valid: S.boolean(),
        revision: S.integer(),
        review_token: S.string(),
        trust: S.string(),
        delivery_enabled: S.boolean(),
        file_mode: S.boolean(),
        running_revision: revision,
        file_active: names,
        proposed_selection: names,
        missing_destinations: names,
        mounted_revision: revision,
        mounted_active: names,
        excluded_evidence: names,
        conflict_count: S.integer(),
        mounted_status: S.string(),
        changed_destinations: names,
        operator_notice: S.object(),
        capacity: S.record(%{reserve: names, release: names, deny_first: names}),
        live: S.boolean(),
        missed:
          S.array(
            S.record(%{
              event: S.string(),
              fact: S.string(),
              recipient: S.string(),
              reason: S.string(),
              immediate: S.boolean()
            })
          ),
        legacy_work:
          S.record(%{
            blocks_activation: S.boolean(),
            guidance: S.string(),
            total: S.integer(),
            by_destination:
              S.array(
                S.record(%{destination: S.string(), open: S.integer(), unsettled: S.integer()})
              ),
            items:
              S.array(
                S.record(%{
                  id: S.string(),
                  owner: S.string(),
                  owner_kind: S.string(),
                  kind: S.string(),
                  blocks_activation: S.boolean(),
                  status: S.string(),
                  open: S.boolean(),
                  destination: S.string()
                })
              )
          }),
        routing_health:
          S.nullable(
            S.record(%{
              admission_timeouts: S.boolean(),
              exhausted: S.integer(),
              status: S.string(),
              count: S.integer(),
              attempts: S.integer(),
              last_sent: S.nullable(S.integer()),
              due: S.nullable(S.integer())
            })
          ),
        transitions: S.object(),
        delegated_work: S.delegated_work(),
        existing_work: S.object(),
        delegation:
          S.record(%{capacity: S.object(), diagnostics: S.object(), removal: S.string()}),
        page: S.integer(),
        page_size: S.integer(),
        total: S.integer(),
        blocked: S.integer(),
        missed_immediate: S.integer(),
        excluded: S.integer(),
        unknown_blocks: S.array(block_selector()),
        conflicts: S.array(names),
        rows: S.array(row),
        rules: S.array(rule)
      },
      ~w(status valid revision review_token rows rules)a
    )
  end
end
