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
  @cloudflare_settings ~w(MONDEK_CLOUDFLARE_ISSUER MONDEK_CLOUDFLARE_AUDIENCE)

  def load!(settings, public_uri) do
    case Map.get(settings, "MONDEK_ACCESS_MODE", "trusted_installation") do
      "trusted_installation" ->
        if Enum.any?(
             Map.values(@token_settings) ++ @cloudflare_settings ++ [@machine_api_setting],
             &Map.has_key?(settings, &1)
           ) do
          raise "Hosted access settings require MONDEK_ACCESS_MODE=cloudflare or pomerium"
        end

        :trusted_installation

      mode when mode in ["cloudflare", "pomerium"] and is_struct(public_uri, URI) ->
        mode = if mode == "cloudflare", do: :cloudflare, else: :pomerium
        tokens = tokens!(settings)
        provider = provider!(mode, settings, public_uri)

        if mode == :cloudflare and Map.has_key?(tokens, :remote_mcp),
          do: raise("Remote MCP ingress requires MONDEK_ACCESS_MODE=pomerium")

        %{
          mode: mode,
          tokens: tokens,
          provider: provider,
          origin: URI.to_string(public_uri),
          version: :crypto.hash(:sha256, :erlang.term_to_binary({provider, public_uri}))
        }

      mode when mode in ["cloudflare", "pomerium"] ->
        raise "Hosted access requires MONDEK_DEPLOYMENT_MODE=true"

      _ ->
        raise "MONDEK_ACCESS_MODE must be trusted_installation, cloudflare or pomerium"
    end
  end

  defp provider!(:pomerium, settings, origin) do
    if Enum.any?(@cloudflare_settings, &Map.has_key?(settings, &1)) do
      raise "Cloudflare settings require MONDEK_ACCESS_MODE=cloudflare"
    end

    %{
      name: "pomerium",
      algorithm: "ES256",
      issuer: origin.host,
      audience: origin.host,
      jwks_url: URI.to_string(origin) <> "/.well-known/pomerium/jwks.json"
    }
  end

  defp provider!(:cloudflare, settings, _), do: cloudflare!(settings)

  defp cloudflare!(settings) do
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

  defp tokens!(settings) do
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

    if !Map.has_key?(tokens, :operator), do: raise("MONDEK_OPERATOR_INGRESS_TOKEN is required")

    tokens =
      Map.merge(tokens, MondekWeb.MachineAPI.load!(Map.get(settings, @machine_api_setting)))

    values = Map.values(tokens)
    if Enum.uniq(values) != values, do: raise("Ingress tokens must be distinct")
    tokens
  end
end
