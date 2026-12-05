# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.AccessConfig do
  @moduledoc false

  @surfaces [:operator, :runner, :policy, :git, :mcp]
  @token_settings Map.new(@surfaces, fn surface ->
                    {surface,
                     "MONDEK_#{surface |> Atom.to_string() |> String.upcase()}_INGRESS_TOKEN"}
                  end)

  def load!(settings, deployment?) do
    case Map.get(settings, "MONDEK_ACCESS_MODE", "trusted_installation") do
      "trusted_installation" ->
        if Enum.any?(@token_settings, fn {_, name} -> Map.has_key?(settings, name) end) do
          raise "Ingress tokens require MONDEK_ACCESS_MODE=cloudflare"
        end

        :trusted_installation

      "cloudflare" when deployment? ->
        %{mode: :cloudflare, tokens: tokens!(settings)}

      "cloudflare" ->
        raise "Cloudflare access requires MONDEK_DEPLOYMENT_MODE=true"

      _ ->
        raise "MONDEK_ACCESS_MODE must be trusted_installation or cloudflare"
    end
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
    values = Map.values(tokens)
    if Enum.uniq(values) != values, do: raise("Ingress tokens must be distinct")
    tokens
  end
end
