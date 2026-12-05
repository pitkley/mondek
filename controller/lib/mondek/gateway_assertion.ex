# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.GatewayAssertion do
  @moduledoc false

  def header(%{name: "cloudflare"}), do: "cf-access-jwt-assertion"
  def header(%{name: "pomerium"}), do: "x-pomerium-jwt-assertion"
  def header(%{name: "oidc"}), do: "x-mondek-oidc-id-token"

  def from_request(conn, provider) do
    case Plug.Conn.get_req_header(conn, header(provider)) do
      [] ->
        {:error, 401}

      [token] ->
        case verify(token, provider) do
          {:ok, _} = proof -> proof
          :error -> {:error, 403}
        end

      _ ->
        {:error, 403}
    end
  end

  def verify(token, config, now \\ System.system_time(:second))

  def verify(token, config, now) when is_binary(token) and byte_size(token) <= 8192 do
    %{name: name, issuer: issuer, jwks_url: url, algorithm: algorithm} = config

    with [header, payload, signature] <- :binary.split(token, ".", [:global]),
         {:ok, %{"alg" => ^algorithm, "kid" => kid} = fields} <- decode_object(header),
         false <- Map.has_key?(fields, "crit"),
         false <- Map.has_key?(fields, "b64"),
         true <- is_binary(kid) and byte_size(kid) in 1..256,
         {:ok, claims} <- decode_object(payload),
         %{
           "iss" => ^issuer,
           "iat" => issued,
           "exp" => expires
         } <- claims,
         {:ok, identity} <- identity(config, fields, claims),
         true <- is_integer(issued) and is_integer(expires) and issued <= now and now < expires,
         true <- valid_not_before?(claims, now),
         {:ok, signature} <- Base.url_decode64(signature, padding: false),
         {:ok, key} <- Mondek.GatewayKeys.fetch(url, kid, key_profile(name)),
         true <- valid_signature?(algorithm, header <> "." <> payload, signature, key) do
      {:ok, Map.merge(identity, %{provider: name, issuer: issuer, expires: expires})}
    else
      _ -> :error
    end
  end

  def verify(_, _, _), do: :error

  defp key_profile("oidc"), do: :oidc
  defp key_profile(_), do: :strict

  defp decode_object(encoded) do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, %Jason.OrderedObject{values: fields}} <-
           Jason.decode(json, objects: :ordered_objects),
         object = Map.new(fields),
         true <- map_size(object) == length(fields) do
      {:ok, object}
    else
      _ -> :error
    end
  end

  defp identity(
         %{name: "cloudflare", audience: audience},
         _,
         %{"type" => "app", "aud" => [audience], "sub" => subject} = claims
       ) do
    if valid_subject?(subject) and not Map.has_key?(claims, "common_name"),
      do: {:ok, %{subject: subject}}
  end

  defp identity(
         %{name: "cloudflare"},
         _,
         %{"type" => "app", "aud" => [audience], "sub" => "", "common_name" => id}
       )
       when is_binary(audience) and is_binary(id),
       do: {:ok, %{service_identity: {audience, id}}}

  defp identity(%{name: "cloudflare"}, _, _), do: :error

  defp identity(config, fields, %{"sub" => subject} = claims) do
    if valid_subject?(subject) and valid_audience?(config, claims) and
         valid_identity?(config.name, fields),
       do: {:ok, %{subject: subject}}
  end

  defp identity(_, _, _), do: :error

  defp valid_subject?(subject) do
    is_binary(subject) and byte_size(subject) in 1..512 and String.trim(subject) != "" and
      not String.contains?(subject, <<0>>)
  end

  defp valid_audience?(%{name: "pomerium", audience: audience}, %{"aud" => provided}),
    do: provided == audience

  defp valid_audience?(%{name: "oidc", audience: client_id}, %{"aud" => provided} = claims) do
    provided in [client_id, [client_id]] and Map.get(claims, "azp", client_id) == client_id
  end

  defp valid_audience?(_, _), do: false

  defp valid_identity?("pomerium", _), do: true
  defp valid_identity?("oidc", header), do: Map.get(header, "typ", "JWT") == "JWT"

  defp valid_not_before?(%{"nbf" => value}, now), do: is_integer(value) and value <= now
  defp valid_not_before?(_, _), do: true

  defp valid_signature?("RS256", message, signature, {:RSAPublicKey, _, _} = key),
    do: :public_key.verify(message, :sha256, signature, key)

  defp valid_signature?("ES256", message, <<r::256, s::256>>, {:p256, point}) do
    # Compact JWS carries fixed-width R/S while OTP verifies a DER signature.
    signature = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
    :crypto.verify(:ecdsa, :sha256, message, signature, [point, :secp256r1])
  rescue
    _ in [ArgumentError, ErlangError] -> false
  end

  defp valid_signature?(_, _, _, _), do: false
end
