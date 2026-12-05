# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.V1.CorrelationController do
  use MondekWeb.API.Controller
  def open_api_operation(action), do: MondekWeb.API.Contract.operation(action)

  def case_control_preview(conn, %{"id" => id} = p),
    do: respond(conn, Mondek.CaseControls.preview(id, Map.delete(p, "id")))

  def case_control_apply(conn, %{"review_token" => token}),
    do:
      respond(
        conn,
        Mondek.CaseControls.apply(token, Mondek.Monitoring.now(), operator_actor(conn))
      )

  def correlation_candidates(conn, params),
    do: MondekWeb.API.Read.run(conn, &Mondek.Correlations.candidates(params, &1))

  def correlation_cases(conn, params),
    do: MondekWeb.API.Read.run(conn, fn _ -> Mondek.Correlations.list(params) end)

  def correlation_case(conn, %{"id" => id} = params),
    do: MondekWeb.API.Read.run(conn, fn _ -> Mondek.Correlations.detail(id, params) end)

  def correlation_preview(conn, params), do: respond(conn, Mondek.Correlations.preview(params))

  def correlation_apply(conn, %{"review_token" => token}),
    do:
      respond(
        conn,
        Mondek.Correlations.apply(token, Mondek.Monitoring.now(), operator_actor(conn))
      )

  def correlation_rules(conn, _params),
    do: MondekWeb.API.Read.run(conn, fn _ -> Mondek.CorrelationAutomationPolicy.rules() end)

  def correlation_rule(conn, %{"id" => id} = params),
    do: respond(conn, Mondek.CorrelationAutomationPolicy.set_rule(id, Map.delete(params, "id")))

  def correlation_override_preview(conn, params),
    do: respond(conn, Mondek.CorrelationAutomationPolicy.preview_override(params))

  def correlation_override_apply(conn, %{"review_token" => token}),
    do: respond(conn, Mondek.CorrelationAutomationPolicy.apply_override(token))

  def correlation_relationship_preview(conn, params),
    do: respond(conn, Mondek.CorrelationRelationships.preview(params))

  def correlation_relationship_apply(conn, %{"review_token" => token}),
    do:
      respond(
        conn,
        Mondek.CorrelationRelationships.apply(
          token,
          Mondek.Monitoring.now(),
          operator_actor(conn)
        )
      )

  def correlation_decision_request(conn, params),
    do: respond(conn, Mondek.CorrelationProviderDecisions.request(params))

  def correlation_decision_preview(conn, %{"request_id" => id}),
    do: respond(conn, Mondek.CorrelationProviderDecisions.preview(id))

  def correlation_decision_apply(conn, %{"review_token" => token}),
    do: respond(conn, Mondek.CorrelationProviderDecisions.apply(token, nil, operator_actor(conn)))
end
