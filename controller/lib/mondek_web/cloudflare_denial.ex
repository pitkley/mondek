# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.CloudflareDenial do
  @moduledoc false
  alias Mondek.GatewayAssertion
  alias MondekWeb.MachineAPI
  require Logger

  @max_entries 4
  @ray ~r/\A[0-9a-fA-F]{16}(?:-[A-Z]{3})?\z/
  @audience ~r/\A[a-f0-9]{64}\z/
  @revision ~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/

  def log(conn, config, segments, canonical?, reason) do
    {claims, checks} = GatewayAssertion.cloudflare_denial_evidence(conn, config.provider, reason)
    signature_verified = checks.signature == :passed
    claims_verified = signature_verified and checks.issuer == :passed

    {aud, route_grant} =
      audience_evidence(claims, config, conn, segments, canonical?, claims_verified)

    Logger.warning(%{
      event: :cloudflare_machine_auth_denied,
      cf_ray: ray(conn),
      build: build(),
      reason: reason,
      assertion_header_count:
        length(Plug.Conn.get_req_header(conn, GatewayAssertion.header(config.provider))),
      signature_verified: signature_verified,
      claims_verified: claims_verified,
      checks: Map.merge(checks, %{type: application_type(claims), route_grant: route_grant}),
      aud: aud,
      common_name: claim_evidence(claims, "common_name"),
      sub: subject_evidence(claims)
    })
  end

  defp audience_evidence(nil, _, _, _, _, _) do
    {%{
       shape: :unavailable,
       array_count: nil,
       values: [],
       values_truncated: false,
       values_redacted: false,
       malformed_entries: [],
       malformed_entries_truncated: false,
       operator_aud_present: nil,
       machine_aud_present: nil,
       exact_grant_match: nil
     }, :skipped}
  end

  defp audience_evidence(claims, config, conn, segments, canonical?, verified?) do
    {shape, count, entries} = audience_shape(Map.fetch(claims, "aud"))
    {values, malformed} = Enum.split_with(entries, &valid_audience?/1)

    {machine_aud_present, grants} =
      service_candidates(values, claims["common_name"], config.cloudflare_clients)

    evidence = %{
      shape: shape,
      array_count: count,
      values: if(verified?, do: Enum.take(values, @max_entries), else: []),
      values_truncated: length(values) > @max_entries,
      values_redacted: values != [] and not verified?,
      malformed_entries: malformed |> Enum.take(@max_entries) |> Enum.map(&malformed_entry/1),
      malformed_entries_truncated: length(malformed) > @max_entries,
      operator_aud_present: config.provider.audience in values,
      machine_aud_present: machine_aud_present,
      exact_grant_match: grants != []
    }

    route_grant =
      cond do
        grants == [] -> :skipped
        canonical? and Enum.any?(grants, &MachineAPI.allowed?(conn, segments, &1)) -> :passed
        true -> :failed
      end

    {evidence, route_grant}
  end

  defp service_candidates([], _, _), do: {false, []}

  defp service_candidates(values, id, clients) do
    audiences = MapSet.new(values)

    matching =
      Enum.filter(clients, fn {{audience, _}, _} -> MapSet.member?(audiences, audience) end)

    grants = for {{_, ^id}, {:machine_api, _, operations}} <- matching, do: operations
    {matching != [], grants}
  end

  defp audience_shape(:error), do: {:missing, nil, []}
  defp audience_shape({:ok, values}) when is_list(values), do: {:array, length(values), values}
  defp audience_shape({:ok, value}), do: {json_type(value), nil, [value]}

  defp valid_audience?(value) when is_binary(value) and byte_size(value) == 64,
    do: Regex.match?(@audience, value)

  defp valid_audience?(_), do: false

  defp malformed_entry(value) when is_binary(value),
    do: %{type: :string, length_bytes: byte_size(value)}

  defp malformed_entry(value), do: %{type: json_type(value)}

  defp claim_evidence(nil, _), do: %{present: nil, type: :unavailable}

  defp claim_evidence(claims, name) do
    case Map.fetch(claims, name) do
      {:ok, value} -> %{present: true, type: json_type(value)}
      :error -> %{present: false, type: :missing}
    end
  end

  defp subject_evidence(claims) do
    evidence = claim_evidence(claims, "sub")
    empty = if evidence.type == :string, do: claims["sub"] == "", else: nil
    Map.put(evidence, :empty, empty)
  end

  defp application_type(nil), do: :skipped
  defp application_type(%{"type" => "app"}), do: :passed
  defp application_type(_), do: :failed

  defp json_type(value) when is_binary(value), do: :string
  defp json_type(value) when is_list(value), do: :array
  defp json_type(value) when is_map(value), do: :object
  defp json_type(value) when is_number(value), do: :number
  defp json_type(value) when is_boolean(value), do: :boolean
  defp json_type(nil), do: :null

  defp ray(conn) do
    with [value] when byte_size(value) in [16, 20] <- Plug.Conn.get_req_header(conn, "cf-ray"),
         true <- Regex.match?(@ray, value) do
      value
    else
      _ -> nil
    end
  end

  defp build do
    revision = System.get_env("MONDEK_BUILD_REVISION", "")

    %{
      version: to_string(Application.spec(:mondek, :vsn)),
      revision:
        if(byte_size(revision) in [40, 64] and Regex.match?(@revision, revision), do: revision)
    }
  end
end
