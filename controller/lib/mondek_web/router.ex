# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {MondekWeb.PreviewLayouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug :require_json_write
  end

  # Browser forms can reach loopback services cross-origin. JSON writes require a
  # non-simple content type, so browsers must pass CORS preflight first; this API
  # does not grant cross-origin access. LiveView forms use the CSRF-protected path.
  defp require_json_write(%Plug.Conn{method: method} = conn, _)
       when method in ["POST", "PUT", "PATCH", "DELETE"] do
    content_type = conn |> get_req_header("content-type") |> List.first()

    if is_binary(content_type) and
         match?({:ok, "application", "json", _}, Plug.Conn.Utils.media_type(content_type)) do
      conn
    else
      conn
      |> put_resp_content_type("application/json")
      |> MondekWeb.API.Response.error(
        415,
        "unsupported_media_type",
        "API writes require application/json."
      )
      |> halt()
    end
  end

  defp require_json_write(conn, _), do: conn

  get "/api/docs", MondekWeb.API.SpecController, :docs
  get "/health", MondekWeb.API.V1.SystemController, :health

  get "/configuration.git/info/refs", MondekWeb.ConfigurationGitController, :info
  post "/configuration.git/git-upload-pack", MondekWeb.ConfigurationGitController, :upload

  post "/configuration.git/git-receive-pack",
       MondekWeb.ConfigurationGitController,
       :receive_pack

  scope "/auth", MondekWeb do
    pipe_through :browser
    post "/logout", OperatorSessionController, :logout
  end

  live_session :operator_ui,
    session: {MondekWeb.OperatorLive, :page_session, []},
    on_mount: [MondekWeb.OperatorLive, MondekWeb.IncidentFavicon] do
    scope "/", MondekWeb do
      pipe_through :browser
      live "/", NextOverviewLive, :index
      live "/guide", GuideLive, :guide
      live "/licenses", LicensesLive, :index
      get "/licenses/notices", LicenseController, :notices
      live "/results/:id", NextOverviewLive, :result
      live "/results/:id/full", NextOverviewLive, :result_page
      live "/expected/:id", NextOverviewLive, :expected
      live "/expected/:id/full", NextOverviewLive, :expected
      live "/checks", NextOverviewLive, :checks
      live "/checks/:id/discovery", DiscoveryLive, :show
      live "/checks/:id", NextOverviewLive, :checks_result
      live "/checks/:id/full", NextOverviewLive, :checks_result_page
      live "/executions/:id", ExecutionLive, :show
      live "/coverage", NextOverviewLive, :coverage
      live "/coverage/publishers", PublicationInventoryLive, :index
      live "/coverage/publishers/:id", PublisherLive, :show
      live "/coverage/diagnostics/:id", NextOverviewLive, :coverage_diagnostic
      live "/coverage/diagnostics/:id/full", NextOverviewLive, :coverage_diagnostic
      live "/coverage/:id", NextOverviewLive, :coverage_result
      live "/coverage/:id/full", NextOverviewLive, :coverage_result
      live "/maintenance", MaintenanceLive, :index
      live "/maintenance/new", MaintenanceLive, :new
      live "/maintenance/series/:id/full", MaintenanceLive, :series
      live "/maintenance/series/:id", MaintenanceLive, :series
      live "/maintenance/:id/full", MaintenanceLive, :edit
      live "/maintenance/:id", MaintenanceLive, :edit
      live "/incidents/cases", CorrelationLive, :index
      live "/incidents/cases/:id", CorrelationLive, :show
      live "/incidents", NextIncidentsLive, :index
      live "/incidents/health/:id", NextIncidentsLive, :health
      live "/incidents/loss/:id", NextIncidentsLive, :loss
      live "/incidents/health/:id/full", NextIncidentsLive, :health
      live "/incidents/loss/:id/full", NextIncidentsLive, :loss
      live "/notifications", NotificationsLive, :notifications
      live "/notifications/decisions", NotificationDecisionsLive, :index
      live "/notifications/:id/full", NotificationsLive, :notification
      live "/notifications/:id", NotificationsLive, :notification
      live "/configuration/history", ConfigurationRepositoryLive, :index
      live "/configuration/rules", ConfigurationRulesLive, :index
      live "/configuration/rules/new", ConfigurationRulesLive, :new
      live "/configuration/rules/:id", ConfigurationRulesLive, :edit
      live "/configuration/discovery/changes/:id", DiscoveryConfigurationLive, :receipt
      live "/configuration/discovery/:id", DiscoveryConfigurationLive, :edit
      live "/configuration", ConfigurationLive, :configuration
      live "/configuration/:id", ConfigurationLive, :configuration_detail
      live "/consumer-state", ConsumerStateLive, :index
      live "/runners", RunnersLive, :index
      live "/runners/:id/full", RunnersLive, :show
      live "/runners/:id", RunnersLive, :show
    end
  end

  scope "/api/v1", MondekWeb do
    pipe_through :api
    get "/openapi.json", API.SpecController, :show
    get "/consumer-state", API.V1.ConsumerStateController, :consumer_state
    get "/consumer-state/:id", API.V1.ConsumerStateController, :consumer_state_entry
    post "/runner/state", API.V1.ConsumerStateController, :runner_state, log: false
    get "/snapshot", API.V1.SystemController, :snapshot
    get "/overview", API.V1.SystemController, :overview
    get "/coverage", API.V1.CoverageController, :coverage
    get "/coverage/publishers", API.V1.CoverageController, :coverage_publishers
    get "/publishers/:id", API.V1.PublishersController, :publisher
    get "/publishers/:id/successors", API.V1.PublishersController, :publisher_successors
    get "/publishers/:id/events/:event_id", API.V1.PublishersController, :publisher_event

    get "/publishers/:id/events/:event_id/evidence/:observation_id",
        API.V1.PublishersController,
        :publisher_evidence

    post "/publishers/preview", API.V1.PublishersController, :publisher_preview
    post "/publishers/apply", API.V1.PublishersController, :publisher_apply
    get "/coverage/diagnostics", API.V1.CoverageController, :coverage_diagnostics
    get "/coverage/:id/observers", API.V1.CoverageController, :coverage_observers
    get "/coverage/:id", API.V1.CoverageController, :coverage_scope
    get "/results", API.V1.ResultsController, :checks
    get "/results/:id/inspection", API.V1.ResultsController, :result_inspection
    get "/results/:id/evidence/:observation_id", API.V1.ResultsController, :observation
    get "/results/:id/evidence", API.V1.ResultsController, :evidence
    get "/results/:id", API.V1.ResultsController, :check
    get "/assignments", API.V1.AssignmentsController, :configuration
    get "/configuration/assignments", API.V1.AssignmentsController, :assignment_configurations
    get "/configuration/revision", API.V1.ConfigurationController, :configuration_revision

    post "/configuration/schema-migration/preview",
         API.V1.ConfigurationController,
         :schema_migration_preview

    post "/configuration/policy/plan", API.V1.ConfigurationController, :policy_plan
    post "/configuration/policy/apply", API.V1.ConfigurationController, :policy_apply
    get "/configuration/policy/export", API.V1.ConfigurationController, :policy_export
    get "/configuration/policy/values", API.V1.ConfigurationController, :policy_values
    get "/maintenance", API.V1.MaintenanceController, :maintenance_windows
    get "/maintenance/seed/:assignment_id", API.V1.MaintenanceController, :maintenance_seed
    post "/maintenance/preview", API.V1.MaintenanceController, :maintenance_preview
    post "/maintenance/apply", API.V1.MaintenanceController, :maintenance_apply
    get "/maintenance/:id", API.V1.MaintenanceController, :maintenance_window
    post "/maintenance/:id/cancel", API.V1.MaintenanceController, :maintenance_cancel
    post "/maintenance-series/preview", API.V1.MaintenanceController, :maintenance_series_preview
    post "/maintenance-series/apply", API.V1.MaintenanceController, :maintenance_series_apply
    get "/maintenance-series/:id", API.V1.MaintenanceController, :maintenance_series

    post "/maintenance-series/:id/cancel-preview",
         API.V1.MaintenanceController,
         :maintenance_series_cancel_preview

    post "/maintenance-series/:id/cancel",
         API.V1.MaintenanceController,
         :maintenance_series_cancel

    get "/maintenance-projects/:project", API.V1.MaintenanceController, :maintenance_project
    post "/maintenance-projects/plan", API.V1.MaintenanceController, :maintenance_project_plan
    post "/maintenance-projects/apply", API.V1.MaintenanceController, :maintenance_project_apply

    get "/configuration/rules", API.V1.ConfigurationController, :rules
    get "/configuration/rules/seed/:assignment_id", API.V1.ConfigurationController, :rule_seed
    post "/configuration/rules/preview", API.V1.ConfigurationController, :rule_preview
    post "/configuration/rules/apply", API.V1.ConfigurationController, :rule_apply
    get "/configuration/rules/:id", API.V1.ConfigurationController, :rule
    post "/configuration/exception/reset", API.V1.ConfigurationController, :exception_reset
    post "/configuration/bulk/select", API.V1.ConfigurationController, :bulk_select
    post "/configuration/bulk/prepare", API.V1.ConfigurationController, :bulk_prepare
    post "/configuration/bulk/preview", API.V1.ConfigurationController, :bulk_preview
    post "/configuration/bulk/apply", API.V1.ConfigurationController, :bulk_apply
    post "/configuration/bulk/status", API.V1.ConfigurationController, :bulk_status
    get "/runners", API.V1.RunnersController, :runners
    get "/runners/:id", API.V1.RunnersController, :runner

    post "/notification-project/review-legacy-recovery",
         API.V1.LegacyRecoveryController,
         :notification_project_review_legacy_recovery, log: false

    post "/notification-project/resolve-legacy-recovery",
         API.V1.LegacyRecoveryController,
         :notification_project_resolve_legacy_recovery, log: false

    post "/notification-project/decisions",
         API.V1.NotificationsController,
         :notification_decisions, log: false

    post "/notification-project/review-provider-withdrawal",
         API.V1.NotificationsController,
         :review_provider_withdrawal, log: false

    post "/notification-project/withdraw-provider",
         API.V1.NotificationsController,
         :withdraw_provider, log: false

    post "/notification-project/review-send-now",
         API.V1.NotificationsController,
         :review_send_now, log: false

    post "/notification-project/send-now", API.V1.NotificationsController, :send_now, log: false

    post "/notification-project/list-exhausted",
         API.V1.ExhaustedNotificationsController,
         :notification_project_list_exhausted, log: false

    post "/notification-project/review-exhausted-destination",
         API.V1.ExhaustedNotificationsController,
         :notification_project_review_exhausted_destination, log: false

    post "/notification-project/resolve-exhausted-destination",
         API.V1.ExhaustedNotificationsController,
         :notification_project_resolve_exhausted_destination, log: false

    post "/notification-project/review-exhausted",
         API.V1.ExhaustedNotificationsController,
         :notification_project_review_exhausted, log: false

    post "/notification-project/resolve-exhausted",
         API.V1.ExhaustedNotificationsController,
         :notification_project_resolve_exhausted, log: false

    post "/notification-project/review-release",
         API.V1.NotificationsController,
         :notification_project_review_release, log: false

    post "/notification-project/release",
         API.V1.NotificationsController,
         :notification_project_release, log: false

    post "/notification-project/preview",
         API.V1.NotificationsController,
         :notification_project_preview, log: false

    post "/notification-project/apply",
         API.V1.NotificationsController,
         :notification_project_apply, log: false

    post "/notification-project/review-removal",
         API.V1.NotificationsController,
         :notification_project_review_removal, log: false

    post "/notification-project/remove",
         API.V1.NotificationsController,
         :notification_project_remove, log: false

    post "/notification-project/deny", API.V1.NotificationsController, :notification_project_deny,
      log: false

    post "/notification-project/review-restore",
         API.V1.NotificationsController,
         :notification_project_review_restore, log: false

    post "/notification-project/restore",
         API.V1.NotificationsController,
         :notification_project_restore, log: false

    post "/notification-project/review-replacement",
         API.V1.NotificationsController,
         :notification_project_review_replacement, log: false

    post "/notification-project/replace",
         API.V1.NotificationsController,
         :notification_project_replace, log: false

    get "/notifications", API.V1.NotificationsController, :notifications
    get "/notifications/:id", API.V1.NotificationsController, :notification
    get "/assignments/:id", API.V1.AssignmentsController, :assignment
    get "/assignments/:id/configuration", API.V1.AssignmentsController, :assignment_inspection
    post "/assignments/:id/exception/preview", API.V1.ConfigurationController, :exception_preview
    get "/incidents/candidates", API.V1.CorrelationController, :correlation_candidates
    get "/incidents/cases", API.V1.CorrelationController, :correlation_cases
    get "/incidents/cases/:id", API.V1.CorrelationController, :correlation_case

    post "/incidents/cases/:id/control/preview",
         API.V1.CorrelationController,
         :case_control_preview

    post "/incidents/cases/control/apply", API.V1.CorrelationController, :case_control_apply
    post "/incidents/correlation/preview", API.V1.CorrelationController, :correlation_preview
    post "/incidents/correlation/apply", API.V1.CorrelationController, :correlation_apply

    get "/incidents/correlation/rules", API.V1.CorrelationController, :correlation_rules
    put "/incidents/correlation/rules/:id", API.V1.CorrelationController, :correlation_rule

    post "/incidents/correlation/overrides/preview",
         API.V1.CorrelationController,
         :correlation_override_preview

    post "/incidents/correlation/overrides/apply",
         API.V1.CorrelationController,
         :correlation_override_apply

    post "/incidents/relationships/preview",
         API.V1.CorrelationController,
         :correlation_relationship_preview

    post "/incidents/relationships/apply",
         API.V1.CorrelationController,
         :correlation_relationship_apply

    post "/incidents/decisions/request",
         API.V1.CorrelationController,
         :correlation_decision_request

    post "/incidents/decisions/preview",
         API.V1.CorrelationController,
         :correlation_decision_preview

    post "/incidents/decisions/apply", API.V1.CorrelationController, :correlation_decision_apply

    get "/incidents/health", API.V1.IncidentsController, :incidents
    get "/incidents/monitoring-loss", API.V1.IncidentsController, :monitoring_incidents
    get "/incidents/monitoring-loss/:id", API.V1.IncidentsController, :monitoring_incident
    get "/incidents/health/:id", API.V1.IncidentsController, :incident
    post "/runner/control", API.V1.RunnerController, :control
    post "/runner/inventory", API.V1.RunnerController, :inventory
    post "/runner/inventory/urgency-v1", API.V1.RunnerController, :urgency_inventory
    post "/runner/inventory/context-v1", API.V1.RunnerController, :context_inventory
    post "/runner/observations/context-v1", API.V1.RunnerController, :context_observations
    post "/runner/observations", API.V1.RunnerController, :observations
    put "/assignments/:id/configuration", API.V1.AssignmentsController, :save
    post "/notifications/:id/retry", API.V1.NotificationsController, :retry_notification

    post "/incidents/monitoring-loss/:id/acknowledge",
         API.V1.IncidentsController,
         :acknowledge_loss

    post "/incidents/health/:id/acknowledge", API.V1.IncidentsController, :acknowledge
  end
end
