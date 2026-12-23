# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.API.ExhaustedNotificationSchemas do
  @moduledoc false
  alias MondekWeb.API.Schemas, as: S

  def request(operation) do
    fields = %{id: S.string(), action: S.enum(~w(retry abandon))}

    case operation do
      :notification_project_list_exhausted ->
        S.record(%{destination: S.string(), cursor: S.uuid()}, [:destination])

      :notification_project_review_exhausted_destination ->
        S.record(%{destination: S.string(), action: fields.action}, [:destination, :action])

      :notification_project_resolve_exhausted_destination ->
        S.record(%{destination: S.string(), action: fields.action, review_token: S.string()}, [
          :destination,
          :action,
          :review_token
        ])

      :notification_project_review_exhausted ->
        S.record(fields, [:id, :action])

      :notification_project_resolve_exhausted ->
        S.record(Map.put(fields, :review_token, S.string()), [:id, :action, :review_token])
    end
  end

  def response(:notification_project_list_exhausted) do
    fields = %{
      id: S.uuid(),
      recipient: S.string(),
      destination: S.string(),
      purpose: S.string(),
      epoch: S.integer(),
      spent: S.integer()
    }

    S.record(
      %{
        items: S.array(S.record(fields, Enum.sort(Map.keys(fields)))),
        next_cursor: S.nullable(S.uuid()),
        count: S.integer()
      },
      [:items, :next_cursor, :count]
    )
  end

  def response(:notification_project_review_exhausted_destination) do
    fields = %{
      destination: S.string(),
      action: S.enum(~w(retry abandon)),
      count: S.integer(),
      closures: S.integer(),
      new_budget: S.integer(),
      warning: S.string(),
      review_token: S.string()
    }

    S.record(fields, Enum.sort(Map.keys(fields)))
  end

  def response(:notification_project_resolve_exhausted_destination) do
    item =
      S.record(
        %{id: S.uuid(), status: S.enum(~w(pending abandoned skipped)), reason: S.string()},
        [:id, :status]
      )

    S.record(
      %{items: S.array(item), remaining: S.integer(), next_token: S.nullable(S.string())},
      [:items, :remaining, :next_token]
    )
  end

  def response(:notification_project_review_exhausted) do
    fields = %{
      id: S.string(),
      action: S.enum(~w(retry abandon)),
      recipient: S.string(),
      destination: S.string(),
      purpose: S.string(),
      epoch: S.integer(),
      spent: S.integer(),
      new_budget: S.integer(),
      warning: S.string(),
      review_token: S.string()
    }

    S.record(fields, Enum.sort(Map.keys(fields)))
  end

  def response(:notification_project_resolve_exhausted) do
    S.record(%{id: S.string(), status: S.enum(~w(pending abandoned))}, [:id, :status])
  end
end
