# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.LegacyRecoverySchemas do
  @moduledoc false
  alias MondekWeb.API.Schemas, as: S

  def request(operation) do
    fields = %{id: S.string(), action: S.enum(~w(recover abandon))}

    case operation do
      :notification_project_review_legacy_recovery ->
        S.record(fields, [:id, :action])

      :notification_project_resolve_legacy_recovery ->
        S.record(Map.put(fields, :review_token, S.string()), [:id, :action, :review_token])
    end
  end

  def response(:notification_project_review_legacy_recovery) do
    fields = %{
      id: S.string(),
      action: S.enum(~w(recover abandon)),
      recipient: S.nullable(S.string()),
      destination: S.string(),
      contributors: S.integer(),
      warning: S.string(),
      review_token: S.string()
    }

    S.record(fields, Enum.sort(Map.keys(fields)))
  end

  def response(:notification_project_resolve_legacy_recovery) do
    S.record(%{id: S.string(), status: S.enum(~w(pending abandoned))}, [:id, :status])
  end
end
