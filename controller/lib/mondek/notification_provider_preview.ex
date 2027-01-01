# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProviderPreview do
  @moduledoc "Private provider policy for reviewed installation and dispatch."
  @test_build Mix.env() == :test
  alias Mondek.{
    ContextEvidence,
    NotificationProvider,
    NotificationProviderFacts,
    NotificationUrgency
  }

  def load(%{choice_groups: groups} = project) do
    names = for %{"provider" => name} <- groups, uniq: true, do: name

    if names == [] do
      project
    else
      config = read!(names)
      Map.put(project, :provider_review, Map.drop(config, [:url, :bearer_token]))
    end
  end

  def load(project), do: project

  @doc false
  def transport!(%{choice_groups: groups}) do
    names = for %{"provider" => name} <- groups, uniq: true, do: name
    read!(names)
  end

  defp read!([name]) do
    path = System.fetch_env!("MONDEK_NOTIFICATION_DECISIONS_CONFIG")
    bytes = Mondek.WebhookNotification.read_private_file!(path, nil)
    raw = Jason.decode!(bytes)

    true =
      Enum.sort(Map.keys(raw)) ==
        ~w(audiences bearer_token context id inputs reasons roles timeout_ms url)

    true = raw["id"] == name
    true = raw["timeout_ms"] in 1..2000
    true = Regex.match?(~r/\A[!-~]{1,2048}\z/, raw["bearer_token"])
    true = Regex.match?(~r/\A[!-~]{1,2048}\z/, raw["url"])

    %URI{scheme: scheme, host: host, port: port, userinfo: nil, fragment: nil} =
      URI.new!(raw["url"])

    true = scheme == "https" or (@test_build and scheme == "http" and host == "127.0.0.1")
    true = is_binary(host) and host != "" and port in 1..65535

    roles =
      for row <- raw["roles"], into: %{} do
        %{"recipient" => owner, "destination" => dest, "urgency" => level, "role" => role} = row
        true = map_size(row) == 4 and level in ~w(immediate routine)
        {{NotificationUrgency.id!(owner), NotificationUrgency.id!(dest), level}, role}
      end

    true = map_size(roles) == length(raw["roles"]) and map_size(roles) in 1..32

    NotificationProvider.validate_vocabulary!(roles, raw["reasons"])

    context =
      for {code, field} <- raw["context"], into: %{} do
        %{"required" => required, "mappings" => mappings} = field
        true = Map.keys(field) -- ~w(required mappings release_on) == []
        releases = Map.get(field, "release_on", [])
        true = is_list(releases) and length(releases) <= 16

        fields =
          for {schema, %{"key" => key, "values" => values} = mapping} <- mappings, into: %{} do
            true = map_size(mapping) == 2 and Regex.match?(~r/\A[a-f0-9]{64}\z/, schema)

            true =
              Mondek.OutputContext.code?(key) and map_size(values) in 1..16 and
                Enum.all?(Map.keys(values), &Mondek.OutputContext.code?/1)

            {schema, %{key: key, values: values}}
          end

        true = map_size(fields) == map_size(mappings)
        values = Enum.flat_map(Map.values(fields), &Map.values(&1.values))

        true =
          Enum.all?(releases, fn
            [a, b] -> a != b and a in values and b in values
            _ -> false
          end)

        {code, %{required: required, mappings: fields, release_on: releases}}
      end

    true = is_map(raw["context"])
    NotificationProviderFacts.validate!(context)
    known = ~w(menu health requested_urgency) ++ Map.keys(context)
    true = is_map(raw["audiences"])

    for {id, grants} <- raw["audiences"] do
      NotificationUrgency.id!(id)
      validate!(grants, known)
    end

    validate!(raw["inputs"], known)

    %{
      url: raw["url"],
      bearer_token: raw["bearer_token"],
      profile: %{provider_id: name, roles: roles, reasons: raw["reasons"], context: context},
      transport_timeout_ms: raw["timeout_ms"],
      inputs: raw["inputs"],
      audiences: raw["audiences"],
      stamp: :crypto.mac(:hmac, :sha256, MondekWeb.Endpoint.config(:secret_key_base), bytes)
    }
  rescue
    _ -> raise ArgumentError, "Notification provider configuration unavailable or invalid"
  end

  defp read!(_), do: raise(ArgumentError, "Choose one named notification provider")

  defp validate!(list, known) do
    true = is_list(list) and "menu" in list and Enum.uniq(list) == list and list -- known == []
  end

  def annotate(%{provider_review: config} = project, scope, %{decision_required: true} = group) do
    if Enum.any?(project.choice_groups, &(&1["id"] == group.id and &1["provider"] != nil)) do
      menu =
        Map.merge(group, %{
          key: {{0, :individual, "preview", []}, nil, nil},
          group_ids: [group.id]
        })

      review = NotificationProvider.review(menu, config.profile)

      inputs =
        Enum.reduce(review.audiences, config.inputs, fn id, inputs ->
          allowed = Map.fetch!(config.audiences, id)
          Enum.filter(inputs, &(&1 in allowed))
        end)

      {schema, _} = scope.schemas || {nil, nil}

      context =
        for {code, field} <- Enum.sort(config.profile.context) do
          mapping = schema && field.mappings[ContextEvidence.fingerprint(schema)]

          if mapping do
            NotificationProviderFacts.preview(schema, mapping.key, code, mapping.values)

            true =
              Enum.all?(field.release_on, fn [a, b] ->
                for {from, ^a} <- mapping.values, {to, ^b} <- mapping.values do
                  [from, to] in schema[mapping.key]["transitions"]
                end
                |> then(&(&1 != [] and Enum.all?(&1)))
              end)
          end

          %{
            code: code,
            required: field.required,
            release_on: field.release_on,
            approved: code in inputs,
            mapped: not is_nil(mapping),
            complete:
              not is_nil(mapping) and
                map_size(mapping.values) == length(schema[mapping.key]["values"]),
            unknown: if(field.required, do: "fallback", else: "omit")
          }
        end

      Map.put(group, :provider, %{
        id: config.profile.provider_id,
        transport_timeout_ms: config.transport_timeout_ms,
        max_decision_ms: 2000,
        status:
          if(Enum.any?(context, &(&1.required and not (&1.approved and &1.complete))),
            do: "fallback_required_input",
            else: "conditional"
          ),
        audiences: review.audiences,
        inputs: Enum.sort(inputs),
        context: context,
        reasons: review.reasons,
        outcomes: review.outcomes
      })
    else
      group
    end
  rescue
    _ ->
      raise ArgumentError,
            "The notification provider cannot review group #{group.id} or its disclosure scope"
  end

  def annotate(_, _, group), do: group
end
