# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.Schemas do
  @moduledoc "Explicit HTTP schemas. Dynamic consumer metadata and reviewed proposals remain JSON objects."
  alias OpenApiSpex.Schema
  def string, do: %Schema{type: :string}
  def nullable(%OpenApiSpex.Reference{} = schema), do: %Schema{allOf: [schema], nullable: true}
  def nullable(schema), do: %{schema | nullable: true}
  def uuid, do: %Schema{type: :string, format: :uuid}
  def integer, do: %Schema{type: :integer}
  def number, do: %Schema{type: :number}
  def boolean, do: %Schema{type: :boolean}
  def time, do: nullable(%Schema{type: :string, format: :"date-time"})

  def delegated_work do
    record(%{
      provider: enum(~w(unconfigured paused loaded unavailable)),
      pending: integer(),
      started: integer(),
      scheduled: integer(),
      no_reminder: integer(),
      earliest_due: time(),
      undelivered_replacements: integer()
    })
  end

  def object, do: %Schema{type: :object, additionalProperties: true}
  def array(item), do: %Schema{type: :array, items: item}
  def enum(values), do: %Schema{type: :string, enum: values}
  def fields(names, schema), do: Map.new(String.split(names), &{String.to_atom(&1), schema})

  def record(properties, required \\ []),
    do: %Schema{
      type: :object,
      properties: properties,
      required: required,
      additionalProperties: false
    }

  def ref(name), do: %OpenApiSpex.Reference{"$ref": "#/components/schemas/#{name}"}

  defp incident_schema(summary?, types \\ ["individual", "condition"]) do
    schema =
      record(
        Map.merge(
          fields(
            "id assignment_id stream_id result_key condition_incident_id environment environment_label check_label result_label runner_label display_title label scope_kind source_id runner_id closure_reason acknowledgement_mode acknowledgement_note acknowledgement_scope kind ui_path incident_kind namespace key",
            nullable(string())
          ),
          Map.merge(
            fields("opened_at closed_at acknowledged_until acknowledged_at", time()),
            Map.merge(
              fields(
                "opening_observation_id latest_observation_id latest_failure_observation_id closing_observation_id",
                nullable(uuid())
              ),
              %{
                closure_reasons: array(string()),
                impacts: array(record(%{key: string(), label: string()}, [:key, :label])),
                health: nullable(enum(~w(OK WARN CRIT UNKNOWN))),
                status: enum(~w(open closed)),
                incident_type: enum(~w(individual condition)),
                member_count: nullable(integer()),
                open_contributions: integer(),
                contribution_count: integer(),
                open_contribution_count: integer(),
                result_count: integer(),
                observer_count: integer(),
                matching_result_count: integer(),
                scope_filtered: boolean(),
                opening_generation: nullable(integer()),
                attention_revision: integer(),
                acknowledgement_revision: integer(),
                acknowledgement_active: boolean(),
                target: nullable(ref("Target")),
                correlation: nullable(ref("CorrelationMembership"))
              }
            )
          )
        ),
        [:id, :status, :incident_type]
      )

    if summary? do
      %{
        schema
        | required:
            schema.required ++
              ~w(display_title check_label result_label environment_label runner_label acknowledgement_active)a,
          properties:
            Map.merge(schema.properties, %{
              display_title: string(),
              acknowledgement_active: boolean(),
              incident_type: enum(types)
            })
      }
    else
      schema
    end
  end

  def definitions do
    Map.merge(MondekWeb.API.WorkflowSchemas.definitions(), %{
      "Error" =>
        record(
          %{
            error:
              record(%{code: string(), message: string(), details: object()}, [:code, :message]),
            request_id: string()
          },
          [:error, :request_id]
        ),
      "Meta" => %Schema{
        type: :object,
        required: [:as_of],
        properties: %{
          as_of: time(),
          total: integer(),
          page: integer(),
          page_size: integer(),
          next_page: nullable(integer())
        },
        additionalProperties: true
      },
      "Target" =>
        record(%{kind: nullable(string()), key: nullable(string()), label: nullable(string())}),
      "DeferredOutputClaim" =>
        record(
          %{
            check_key: string(),
            output_key: string(),
            reason: string(),
            evaluated_at: time(),
            owner_stream_id: uuid(),
            owner_assignment_id: string(),
            owner_generation: nullable(integer())
          },
          [:check_key, :output_key, :reason]
        ),
      "CurrentResult" =>
        record(
          Map.merge(
            fields(
              "health knowledge summary diagnostic execution_summary reported_health",
              nullable(string())
            ),
            Map.merge(
              fields(
                "source_at confirmed_evaluated_at started_at evaluated_at received_at reported_source_at",
                time()
              ),
              Map.merge(
                fields(
                  "confirmed_observation_id confirmed_session_id observation_id session_id",
                  nullable(uuid())
                ),
                %{
                  generation: nullable(integer()),
                  confirmed_generation: nullable(integer()),
                  value: nullable(number()),
                  complete: nullable(boolean()),
                  deferral: ref("DeferredOutputClaim")
                }
              )
            )
          )
        ),
      "OutputQualification" =>
        record(
          %{
            duration_seconds: %Schema{type: :integer, minimum: 0, maximum: 86_400},
            effective_health: nullable(enum(~w(OK WARN CRIT))),
            effective_observation_id: nullable(uuid()),
            pending: %Schema{type: :array, maxItems: 2, items: ref("PendingOutputSeverity")}
          },
          ~w(duration_seconds effective_health effective_observation_id pending)a
        ),
      "PendingOutputSeverity" =>
        record(
          %{health: enum(~w(WARN CRIT)), first_observation_id: uuid(), started_at: time()},
          ~w(health first_observation_id started_at)a
        ),
      "Result" =>
        record(
          Map.merge(
            fields(
              "id assignment_id result_key label check_label runner_id runner_label source_id source_key source_revision definition_revision environment environment_label retirement_reason ui_path",
              nullable(string())
            ),
            %{
              retired: boolean(),
              params_owner: nullable(string()),
              desired_generation: nullable(integer()),
              authorized_generation: nullable(integer()),
              prepared_generation: nullable(integer()),
              active_generation: nullable(integer()),
              observed_generation: nullable(integer()),
              check_group: nullable(object()),
              condition: nullable(object()),
              target: ref("Target"),
              qualification: nullable(ref("OutputQualification")),
              predecessor_stream_id: nullable(uuid()),
              current: ref("CurrentResult")
            }
          ),
          [:id, :assignment_id, :current, :target]
        ),
      "ResultMeasurementHistoryRow" =>
        record(
          %{
            stream_id: uuid(),
            observation_id: uuid(),
            generation: integer(),
            disposition: enum(~w(current historical)),
            source_at: time(),
            evaluated_at: time(),
            received_at: time(),
            health: enum(~w(OK WARN CRIT UNKNOWN)),
            summary: string(),
            evidence_path: string()
          },
          ~w(stream_id observation_id generation disposition source_at evaluated_at received_at health summary evidence_path)a
        ),
      "Incident" => incident_schema(false),
      "IncidentSummary" => incident_schema(true),
      "IndividualIncidentSummary" => incident_schema(true, ["individual"]),
      "SharedIncidentSummary" => incident_schema(true, ["condition"]),
      "RecordedMeasurement" =>
        record(
          %{
            status: enum(~w(available unavailable)),
            basis: nullable(enum(~w(latest_failure opening_failure notification_reference))),
            measurement: nullable(ref("IncidentMeasurement")),
            gaps: %Schema{type: :array, maxItems: 3, items: ref("IncidentEvidenceGap")}
          },
          [:status, :basis, :measurement, :gaps]
        ),
      "IncidentEvidenceGap" =>
        record(
          %{
            role: enum(~w(latest_failure opening_failure notification_reference)),
            observation_id: nullable(uuid()),
            reason:
              enum(
                ~w(missing_reference observation_unavailable out_of_scope result_not_in_observation not_a_failure)
              )
          },
          [:role, :observation_id, :reason]
        ),
      "IncidentMeasurement" =>
        record(
          %{
            result_key: string(),
            health: enum(~w(WARN CRIT)),
            summary: string(),
            details: nullable(string()),
            value: nullable(number()),
            impacts: array(object()),
            source_at: time(),
            evaluated_at: time(),
            received_at: time(),
            observation_id: uuid(),
            provenance: ref("IncidentMeasurementProvenance")
          },
          [
            :result_key,
            :health,
            :summary,
            :details,
            :observation_id,
            :source_at,
            :evaluated_at,
            :received_at,
            :provenance
          ]
        ),
      "IncidentMeasurementProvenance" =>
        record(
          Map.merge(
            fields(
              "assignment_id stream_id installation_id session_id disposition source_revision definition_revision",
              nullable(string())
            ),
            %{generation: integer(), sequence: integer()}
          ),
          ~w(assignment_id stream_id installation_id session_id disposition source_revision definition_revision generation sequence)a
        ),
      "IncidentContribution" =>
        record(
          %{
            incident: ref("IncidentSummary"),
            stream: nullable(ref("Result")),
            assignment: nullable(ref("Assignment")),
            contribution_state: string(),
            last_failure_health: string(),
            recorded_measurement: ref("RecordedMeasurement"),
            evidence_ids: object(),
            coverage: object()
          },
          [:incident, :recorded_measurement]
        ),
      "Assignment" =>
        record(
          Map.merge(
            fields(
              "id label source_id source_key source_revision definition_revision runner_id runner_label environment environment_label params_owner parameter_contract retirement_reason configuration_stage parameter_schema_fingerprint",
              nullable(string())
            ),
            Map.merge(
              fields(
                "revision desired_generation prepared_generation authorized_generation active_generation observed_generation result_count",
                nullable(integer())
              ),
              Map.merge(fields("interval_seconds timeout_seconds freshness_seconds", number()), %{
                retired: boolean(),
                retired_at: time()
              })
            )
          ),
          [:id]
        ),
      "EvidenceResult" =>
        record(
          %{
            key: string(),
            health: enum(~w(OK WARN CRIT UNKNOWN)),
            summary: string(),
            details: nullable(string()),
            value: nullable(number()),
            source_at: time(),
            deferral: ref("DeferredOutputOwner")
          },
          [:key, :health, :summary]
        ),
      "Evidence" =>
        record(
          Map.merge(
            fields("id assignment_id installation_id session_id disposition", string()),
            Map.merge(
              fields("generation sequence", integer()),
              Map.merge(fields("started_at evaluated_at received_at", time()), %{
                complete: boolean(),
                diagnostic: nullable(string()),
                result: nullable(ref_schema("EvidenceResult")),
                result_present: boolean(),
                configuration_retained: boolean(),
                configuration_provenance: nullable(ref_schema("ConfigurationProvenance"))
              })
            )
          ),
          [:id, :assignment_id, :result_present, :configuration_retained]
        ),
      "ObservationEnvelope" =>
        record(
          %{
            version: %Schema{type: :integer, enum: [1]},
            installation_id: uuid(),
            session_id: uuid(),
            reports: %Schema{type: :array, minItems: 1, maxItems: 32, items: object()}
          },
          [:version, :installation_id, :session_id, :reports]
        )
        |> Map.put(:additionalProperties, true),
      "ObservationReceipt" => observation_receipt(%{}),
      "ContextObservationReceipt" =>
        observation_receipt(%{
          admitted_features: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 1,
            items: enum(["notification_context_v1"])
          }
        }),
      "ControlRequest" => %Schema{
        type: :object,
        required: [:version, :installation_id, :session_id, :boot],
        properties: %{
          version: %Schema{type: :integer, enum: [1]},
          installation_id: uuid(),
          session_id: uuid(),
          boot: %Schema{type: :integer, minimum: 1},
          features: array(string()),
          runner_label: nullable(string()),
          status: object(),
          prepared: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :integer, minimum: 1, maximum: 2_147_483_647}
          },
          active: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :integer, minimum: 1, maximum: 2_147_483_647}
          },
          wait_seconds: %Schema{type: :integer, minimum: 0, maximum: 10}
        },
        additionalProperties: true
      },
      "ControlReceipt" =>
        record(
          %{
            version: integer(),
            assignments_authoritative: boolean(),
            assignments: %Schema{type: :array, maxItems: 512, items: ref("RunnerAssignment")},
            authorized: %Schema{type: :object, additionalProperties: integer()},
            features: array(string()),
            inventory_refresh: object()
          },
          [:version, :assignments_authoritative, :assignments, :authorized]
        ),
      "InventoryRequest" => inventory_request("InventoryCheck"),
      "ContextInventoryRequest" => inventory_request("ContextInventoryCheck"),
      "ContextInventoryReceipt" =>
        inventory_receipt(%{
          admitted_features: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 2,
            uniqueItems: true,
            description: "Includes notification_context_v1 and any declared urgency feature.",
            items: enum(~w(notification_context_v1 notification_urgency_v1))
          }
        }),
      "UrgencyInventoryRequest" => inventory_request("UrgencyInventoryCheck"),
      "InventoryReceipt" => inventory_receipt(%{}),
      "UrgencyInventoryReceipt" =>
        inventory_receipt(%{
          admitted_features: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 1,
            items: enum(["notification_urgency_v1"])
          }
        }),
      "CanonicalReport" => %Schema{
        type: :object,
        required: [
          :id,
          :assignment_id,
          :installation_id,
          :session_id,
          :generation,
          :sequence,
          :started_at,
          :evaluated_at,
          :complete,
          :results
        ],
        properties: %{
          id: uuid(),
          assignment_id: uuid(),
          installation_id: uuid(),
          session_id: uuid(),
          generation: %Schema{type: :integer, minimum: 1, maximum: 2_147_483_647},
          sequence: %Schema{type: :integer, minimum: 1, maximum: 9_223_372_036_854_775_806},
          started_at: %Schema{type: :string, format: :"date-time"},
          evaluated_at: %Schema{type: :string, format: :"date-time"},
          complete: boolean(),
          diagnostic: nullable(string()),
          results: %Schema{type: :array, maxItems: 16, items: ref("CanonicalResult")}
        },
        additionalProperties: true
      }
    })
    |> Map.merge(MondekWeb.API.RunnerSchemas.definitions())
    |> Map.merge(MondekWeb.API.ConsumerStateSchemas.definitions())
    |> Map.merge(MondekWeb.API.CorrelationSchemas.definitions())
  end

  defp observation_receipt(extra),
    do:
      record(
        Map.merge(extra, %{
          version: %Schema{type: :integer, enum: [1]},
          dispositions:
            array(
              record(
                %{
                  id: nullable(uuid()),
                  disposition: enum(~w(current historical duplicate conflict rejected)),
                  original_disposition: enum(~w(current historical)),
                  reason: string(),
                  error: string()
                },
                [:id, :disposition]
              )
            )
        }),
        [:version, :dispositions] ++ Map.keys(extra)
      )

  defp inventory_request(check_schema) do
    %Schema{
      type: :object,
      required: [
        :version,
        :installation_id,
        :session_id,
        :boot,
        :source_id,
        :inventory_revision,
        :source_revision,
        :complete,
        :checks
      ],
      properties: %{
        version: %Schema{type: :integer, enum: [1]},
        installation_id: uuid(),
        session_id: uuid(),
        boot: integer(),
        source_id: string(),
        inventory_revision: integer(),
        source_revision: string(),
        complete: %Schema{type: :boolean, enum: [true]},
        checks: %Schema{type: :array, maxItems: 512, items: ref(check_schema)},
        coverage: ref("CoverageCatalogue"),
        runner_label: nullable(string()),
        restoration_revision: integer()
      },
      additionalProperties: true
    }
  end

  defp inventory_receipt(extra) do
    record(
      Map.merge(
        %{
          version: integer(),
          source_id: string(),
          inventory_revision: integer(),
          accepted_checks: integer()
        },
        extra
      ),
      [:version, :source_id, :inventory_revision, :accepted_checks] ++ Map.keys(extra)
    )
  end

  # Inline nullable references are represented with allOf for OpenAPI 3.0 consumers.
  defp ref_schema(name), do: %Schema{allOf: [ref(name)]}

  def response(action) do
    data =
      case action do
        :consumer_state ->
          array(ref("ConsumerStateMetadata"))

        :consumer_state_entry ->
          ref("ConsumerStateEntry")

        :runner_state ->
          ref("ConsumerStateReceipt")

        a
        when a in [
               :correlation_candidates,
               :correlation_cases,
               :correlation_case,
               :correlation_preview,
               :correlation_rules,
               :correlation_rule,
               :correlation_override_preview,
               :correlation_override_apply,
               :correlation_relationship_preview,
               :correlation_relationship_apply,
               :correlation_decision_request,
               :correlation_decision_preview,
               :correlation_decision_apply,
               :case_control_preview,
               :case_control_apply,
               :correlation_apply
             ] ->
          MondekWeb.API.CorrelationSchemas.response(a)

        :checks ->
          array(ref("Result"))

        :check ->
          ref("Result")

        :evidence ->
          array(ref("Evidence"))

        :observation ->
          ref("Evidence")

        :configuration ->
          array(ref("Assignment"))

        :assignment ->
          record(
            %{
              check: ref("Assignment"),
              source_mapping: ref("SourceMapping"),
              results: object(),
              ui_path: string()
            },
            [:check, :results]
          )

        :incidents ->
          array(ref("IncidentSummary"))

        :observations ->
          ref("ObservationReceipt")

        :control ->
          ref("ControlReceipt")

        :inventory ->
          ref("InventoryReceipt")

        :context_inventory ->
          ref("ContextInventoryReceipt")

        :context_observations ->
          ref("ContextObservationReceipt")

        :urgency_inventory ->
          ref("UrgencyInventoryReceipt")

        action when action in [:notification_project_apply, :notification_project_remove] ->
          record(%{revision: integer(), live: boolean()}, [:revision, :live])

        :notification_project_review_removal ->
          record(
            %{
              revision: integer(),
              review_token: string(),
              delegated_work: delegated_work(),
              disclosure: string(),
              destinations: array(string()),
              drainers: array(string()),
              scopes: array(string())
            },
            [:revision, :review_token, :disclosure, :destinations, :scopes]
          )

        action when action in [:notification_project_deny, :notification_project_restore] ->
          record(%{status: string(), request_id: string()}, [:status, :request_id])

        :notification_project_review_restore ->
          record(
            %{
              revision: integer(),
              review_token: string(),
              restriction: object(),
              affected_scopes: array(object())
            },
            [:revision, :review_token, :restriction, :affected_scopes]
          )

        :notification_project_review_replacement ->
          record(%{review_token: string(), warning: string()}, [:review_token, :warning])

        :notification_project_replace ->
          record(%{id: string(), message_version: integer()}, [:id, :message_version])

        :notification_project_review_release ->
          record(%{status: string(), review_token: string()}, [:status, :review_token])

        :notification_project_release ->
          record(%{status: string(), id: nullable(string())}, [:status, :id])

        a
        when a in [
               :notification_project_review_exhausted,
               :notification_project_resolve_exhausted
             ] ->
          MondekWeb.API.ExhaustedNotificationSchemas.response(a)

        :notification_project_review_legacy_recovery ->
          MondekWeb.API.LegacyRecoverySchemas.response(
            :notification_project_review_legacy_recovery
          )

        :notification_project_resolve_legacy_recovery ->
          MondekWeb.API.LegacyRecoverySchemas.response(
            :notification_project_resolve_legacy_recovery
          )

        :notification_decisions ->
          item =
            record(%{
              scope: integer(),
              kind: string(),
              episode: uuid(),
              first_eligible: time(),
              initial_health: string(),
              deciding: boolean(),
              generation: integer(),
              outcome: nullable(string()),
              result: nullable(string()),
              deadline: time(),
              recipient: string(),
              destination: string(),
              urgency: string(),
              requested_urgency: string(),
              omission: nullable(integer()),
              due_at: time(),
              authority_id: integer(),
              rescued_at: time(),
              actor: nullable(string()),
              notification: nullable(uuid()),
              delivery: nullable(string()),
              status: string()
            })

          record(
            %{
              items: array(item),
              more: boolean(),
              diagnostics:
                record(
                  fields(
                    "quota_fallbacks provider_failures saturated rescues waiting overdue",
                    integer()
                  )
                )
            },
            [:items, :more, :diagnostics]
          )

        :review_provider_withdrawal ->
          record(
            %{
              revision: integer(),
              terms: string(),
              work: delegated_work(),
              review_token: string()
            },
            ~w(revision terms work review_token)a
          )

        :withdraw_provider ->
          record(%{revision: integer(), work: delegated_work()}, [:revision, :work])

        :review_send_now ->
          record(
            %{
              episode: uuid(),
              recipient: string(),
              destination: string(),
              urgency: string(),
              due_at: time(),
              maximum: integer(),
              review_token: string()
            },
            ~w(episode recipient destination urgency due_at maximum review_token)a
          )

        :send_now ->
          record(%{status: enum(~w(reserved due)), reserved: integer()}, [:status, :reserved])

        :notification_project_list_exhausted ->
          MondekWeb.API.ExhaustedNotificationSchemas.response(
            :notification_project_list_exhausted
          )

        :notification_project_review_exhausted_destination ->
          MondekWeb.API.ExhaustedNotificationSchemas.response(
            :notification_project_review_exhausted_destination
          )

        :notification_project_resolve_exhausted_destination ->
          MondekWeb.API.ExhaustedNotificationSchemas.response(
            :notification_project_resolve_exhausted_destination
          )

        :notification_project_preview ->
          MondekWeb.API.NotificationProjectSchemas.response()

        :schema_migration_preview ->
          MondekWeb.API.SchemaMigrationSchemas.response()

        _ ->
          MondekWeb.API.WorkflowSchemas.response(action)
      end

    if action in reads(), do: record(%{data: data, meta: ref("Meta")}, [:data, :meta]), else: data
  end

  def reads,
    do:
      ~w(consumer_state consumer_state_entry correlation_candidates correlation_cases correlation_case snapshot overview coverage coverage_publishers coverage_diagnostics coverage_observers coverage_scope publisher publisher_successors publisher_event publisher_evidence maintenance_windows maintenance_seed maintenance_window maintenance_series maintenance_project rules configuration_revision policy_export policy_values rule_seed rule runners runner notifications notification assignment_configurations configuration assignment assignment_inspection checks check result_inspection evidence observation incidents incident monitoring_incidents monitoring_incident)a
end
