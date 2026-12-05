# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.AccessConfig do
  @moduledoc false

  @surfaces [:operator, :runner, :policy, :git, :mcp, :remote_mcp]
  @token_settings Map.new(@surfaces, fn surface ->
                    {surface,
                     "MONDEK_#{surface |> Atom.to_string() |> String.upcase()}_INGRESS_TOKEN"}
                  end)

  @machine_api_setting "MONDEK_MACHINE_API_CONFIG_FILE"
  @modes %{"cloudflare" => :cloudflare, "pomerium" => :pomerium, "oidc_gateway" => :oidc_gateway}
  @cloudflare_settings ~w(MONDEK_CLOUDFLARE_ISSUER MONDEK_CLOUDFLARE_AUDIENCE)
  @oidc_settings ~w(MONDEK_OIDC_ISSUER MONDEK_OIDC_CLIENT_ID MONDEK_OIDC_JWKS_URL)

  def load!(settings, public_uri) do
    case Map.get(settings, "MONDEK_ACCESS_MODE", "trusted_installation") do
      "trusted_installation" ->
        if Enum.any?(
             Map.values(@token_settings) ++
               @cloudflare_settings ++ @oidc_settings ++ [@machine_api_setting],
             &Map.has_key?(settings, &1)
           ) do
          raise "Hosted access settings require MONDEK_ACCESS_MODE=cloudflare, pomerium or oidc_gateway"
        end

        :trusted_installation

      name when is_map_key(@modes, name) and is_struct(public_uri, URI) ->
        mode = Map.fetch!(@modes, name)
        validate_provider_settings!(settings, mode)
        provider = provider!(mode, settings, public_uri)
        path = Map.get(settings, @machine_api_setting)
        {machine_tokens, cloudflare_clients} = machine_credentials!(path, provider)
        tokens = tokens!(settings, mode, machine_tokens)

        if mode != :pomerium and Map.has_key?(tokens, :remote_mcp),
          do: raise("Remote MCP ingress requires MONDEK_ACCESS_MODE=pomerium")

        %{
          mode: mode,
          tokens: tokens,
          cloudflare_clients: cloudflare_clients,
          provider: provider,
          origin: URI.to_string(public_uri),
          version: :crypto.hash(:sha256, :erlang.term_to_binary({provider, public_uri}))
        }

      name when is_map_key(@modes, name) ->
        raise "Hosted access requires MONDEK_DEPLOYMENT_MODE=true"

      _ ->
        raise "MONDEK_ACCESS_MODE must be trusted_installation, cloudflare, pomerium or oidc_gateway"
    end
  end

  defp validate_provider_settings!(settings, mode) do
    if mode != :cloudflare and Enum.any?(@cloudflare_settings, &Map.has_key?(settings, &1)) do
      raise "Cloudflare settings require MONDEK_ACCESS_MODE=cloudflare"
    end

    if mode != :oidc_gateway and Enum.any?(@oidc_settings, &Map.has_key?(settings, &1)) do
      raise "OIDC settings require MONDEK_ACCESS_MODE=oidc_gateway"
    end
  end

  defp provider!(:pomerium, _settings, origin) do
    %{
      name: "pomerium",
      algorithm: "ES256",
      issuer: origin.host,
      audience: origin.host,
      jwks_url: URI.to_string(origin) <> "/.well-known/pomerium/jwks.json"
    }
  end

  defp provider!(:oidc_gateway, settings, _) do
    issuer = https_url!(settings, "MONDEK_OIDC_ISSUER")
    jwks_url = https_url!(settings, "MONDEK_OIDC_JWKS_URL")
    client_id = Map.get(settings, "MONDEK_OIDC_CLIENT_ID", "")

    unless Regex.match?(~r/\A[!-~]{1,512}\z/, client_id) do
      raise "MONDEK_OIDC_CLIENT_ID must be the gateway's OIDC client ID"
    end

    %{name: "oidc", algorithm: "RS256", issuer: issuer, audience: client_id, jwks_url: jwks_url}
  end

  defp provider!(:cloudflare, settings, _) do
    issuer = Map.get(settings, "MONDEK_CLOUDFLARE_ISSUER", "")
    audience = Map.get(settings, "MONDEK_CLOUDFLARE_AUDIENCE", "")

    unless Regex.match?(~r/\Ahttps:\/\/[a-z0-9][a-z0-9-]*\.cloudflareaccess\.com\z/, issuer) do
      raise "MONDEK_CLOUDFLARE_ISSUER must be an HTTPS Cloudflare Access team origin"
    end

    unless Regex.match?(~r/\A[a-f0-9]{64}\z/, audience) do
      raise "MONDEK_CLOUDFLARE_AUDIENCE must contain the Cloudflare Access application AUD tag"
    end

    %{
      name: "cloudflare",
      algorithm: "RS256",
      issuer: issuer,
      audience: audience,
      jwks_url: issuer <> "/cdn-cgi/access/certs"
    }
  end

  defp https_url!(settings, name) do
    value = Map.get(settings, name, "")

    case URI.new(value) do
      {:ok,
       %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        value

      _ ->
        raise "#{name} must be an HTTPS URL without credentials, query or fragment"
    end
  end

  defp machine_credentials!(path, %{name: "cloudflare", audience: audience}),
    do: {%{}, MondekWeb.MachineAPI.load!(path, {:cloudflare, audience})}

  defp machine_credentials!(path, _provider),
    do: {MondekWeb.MachineAPI.load!(path), %{}}

  defp tokens!(settings, mode, machine_tokens) do
    tokens =
      for {surface, name} <- @token_settings,
          token = Map.get(settings, name),
          token != nil,
          into: %{} do
        if not Regex.match?(~r/\A[A-Za-z0-9_-]{43,128}\z/, token) do
          raise "#{name} must be a URL-safe token of 43 to 128 characters"
        end

        {surface, token}
      end

    case {mode, Map.has_key?(tokens, :operator)} do
      {:cloudflare, true} ->
        raise "Remove MONDEK_OPERATOR_INGRESS_TOKEN in cloudflare mode"

      {mode, false} when mode != :cloudflare ->
        raise "MONDEK_OPERATOR_INGRESS_TOKEN is required"

      _ ->
        :ok
    end

    tokens = Map.merge(tokens, machine_tokens)

    values = Map.values(tokens)
    if Enum.uniq(values) != values, do: raise("Ingress tokens must be distinct")
    tokens
  end
end
