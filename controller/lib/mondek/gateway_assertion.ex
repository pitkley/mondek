# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.GatewayAssertion do
  @moduledoc false

  @max_token_bytes 8192

  def header(%{name: "cloudflare"}), do: "cf-access-jwt-assertion"
  def header(%{name: "pomerium"}), do: "x-pomerium-jwt-assertion"
  def header(%{name: "oidc"}), do: "x-mondek-oidc-id-token"

  def from_request(conn, provider) do
    case from_request_with_reason(conn, provider) do
      {:error, status, _reason} -> {:error, status}
      proof -> proof
    end
  end

  def from_request_with_reason(conn, provider) do
    case Plug.Conn.get_req_header(conn, header(provider)) do
      [] ->
        {:error, 401, :assertion_missing}

      [token] ->
        case verify_request_token(token, provider) do
          {:ok, _} = proof -> proof
          {:error, reason} -> {:error, 403, reason}
        end

      _ ->
        {:error, 403, :assertion_header_count_invalid}
    end
  end

  defp verify_request_token(token, provider) do
    # An intermediary may combine repeated assertion headers into one value.
    if byte_size(token) <= @max_token_bytes and :binary.match(token, ",") != :nomatch,
      do: {:error, :assertion_header_count_invalid},
      else: verify_with_reason(token, provider, System.system_time(:second))
  end

  def verify(token, config, now \\ System.system_time(:second)) do
    case verify_with_reason(token, config, now) do
      {:error, _reason} -> :error
      proof -> proof
    end
  end

  defp verify_with_reason(token, config, now)
       when is_binary(token) and byte_size(token) <= @max_token_bytes do
    %{name: name, issuer: issuer, jwks_url: url, algorithm: algorithm} = config

    with {:ok, fields, claims, message, signature} <- decode_token(token),
         {:ok, kid} <- validate_header(fields, algorithm),
         :ok <- validate_issuer(claims, issuer),
         {:ok, identity} <- identity(config, fields, claims),
         {:ok, expires} <- validate_timestamps(claims, now),
         {:ok, key} <- Mondek.GatewayKeys.fetch_with_reason(url, kid, key_profile(name)),
         :ok <- verify_signature(algorithm, message, signature, key) do
      case identity do
        {:reject_after_signature, reason} -> {:error, reason}
        proof -> {:ok, Map.merge(proof, %{provider: name, issuer: issuer, expires: expires})}
      end
    end
  end

  defp verify_with_reason(_, _, _), do: {:error, :jwt_format_invalid}

  defp decode_token(token) do
    with [header, payload, signature] <- :binary.split(token, ".", [:global]),
         {:ok, fields} <- decode_object(header),
         {:ok, claims} <- decode_object(payload),
         {:ok, signature} <- Base.url_decode64(signature, padding: false) do
      {:ok, fields, claims, header <> "." <> payload, signature}
    else
      _ -> {:error, :jwt_format_invalid}
    end
  end

  defp validate_header(%{"alg" => alg, "kid" => kid} = fields, alg)
       when is_binary(kid) and byte_size(kid) in 1..256 and
              not is_map_key(fields, "crit") and not is_map_key(fields, "b64"),
       do: {:ok, kid}

  defp validate_header(_, _), do: {:error, :jwt_header_invalid}

  defp validate_issuer(%{"iss" => issuer}, issuer), do: :ok
  defp validate_issuer(_, _), do: {:error, :jwt_issuer_invalid}

  defp validate_timestamps(%{"iat" => issued, "exp" => expires} = claims, now)
       when is_integer(issued) and is_integer(expires) and issued <= now and now < expires do
    if valid_not_before?(claims, now), do: {:ok, expires}, else: {:error, :jwt_timestamps_invalid}
  end

  defp validate_timestamps(_, _), do: {:error, :jwt_timestamps_invalid}

  defp verify_signature(algorithm, message, signature, key) do
    if valid_signature?(algorithm, message, signature, key),
      do: :ok,
      else: {:error, :jwt_signature_invalid}
  end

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

  defp identity(%{name: "cloudflare", audience: operator_audience}, _, claims) do
    case claims do
      %{"type" => "app", "aud" => [audience]} when is_binary(audience) ->
        cloudflare_identity(claims, audience, operator_audience)

      %{"type" => "app"} ->
        {:error, :cloudflare_aud_invalid}

      _ ->
        {:error, :cloudflare_type_invalid}
    end
  end

  defp identity(config, fields, %{"sub" => subject} = claims) do
    if valid_subject?(subject) and valid_audience?(config, claims) and
         valid_identity?(config.name, fields),
       do: {:ok, %{subject: subject}},
       else: {:error, :jwt_claims_invalid}
  end

  defp identity(_, _, _), do: {:error, :jwt_claims_invalid}

  defp cloudflare_identity(%{"common_name" => id} = claims, audience, operator_audience)
       when is_binary(id) do
    # Subject-specific diagnostics require a valid signature and timestamps.
    case Map.fetch(claims, "sub") do
      :error -> {:ok, {:reject_after_signature, :service_sub_missing}}
      {:ok, ""} when audience != operator_audience -> {:ok, %{service_identity: {audience, id}}}
      {:ok, ""} -> {:ok, {:reject_after_signature, :service_audience_unconfigured}}
      {:ok, sub} when is_binary(sub) -> {:ok, {:reject_after_signature, :service_sub_nonempty}}
      _ -> {:ok, {:reject_after_signature, :service_sub_invalid}}
    end
  end

  defp cloudflare_identity(claims, audience, audience)
       when not is_map_key(claims, "common_name") do
    subject = Map.get(claims, "sub")

    if valid_subject?(subject),
      do: {:ok, %{subject: subject}},
      else: {:error, :cloudflare_sub_invalid}
  end

  defp cloudflare_identity(_, _, _), do: {:error, :cloudflare_common_name_invalid}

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
