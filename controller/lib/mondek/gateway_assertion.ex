# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.GatewayAssertion do
  @moduledoc false

  def verify(token, config, now \\ System.system_time(:second))

  def verify(token, %{issuer: issuer, audience: audience, jwks_url: url}, now)
      when is_binary(token) and byte_size(token) <= 8192 do
    with [header, payload, signature] <- :binary.split(token, ".", [:global]),
         {:ok, %{"alg" => "RS256", "kid" => kid} = fields} <- decode_object(header),
         false <- Map.has_key?(fields, "crit"),
         false <- Map.has_key?(fields, "b64"),
         true <- is_binary(kid) and byte_size(kid) in 1..256,
         {:ok, claims} <- decode_object(payload),
         %{
           "type" => "app",
           "iss" => ^issuer,
           "sub" => subject,
           "aud" => audiences,
           "iat" => issued,
           "exp" => expires
         } <- claims,
         true <-
           is_binary(subject) and byte_size(subject) in 1..512 and String.trim(subject) != "" and
             not String.contains?(subject, <<0>>),
         false <- Map.has_key?(claims, "common_name"),
         true <-
           is_list(audiences) and audience in audiences and Enum.all?(audiences, &is_binary/1),
         true <- is_integer(issued) and is_integer(expires) and issued <= now and now < expires,
         true <- valid_not_before?(claims, now),
         {:ok, signature} <- Base.url_decode64(signature, padding: false),
         {:ok, key} <- Mondek.GatewayKeys.fetch(url, kid),
         true <- :public_key.verify(header <> "." <> payload, :sha256, signature, key) do
      {:ok, %{provider: "cloudflare", issuer: issuer, subject: subject, expires: expires}}
    else
      _ -> :error
    end
  end

  def verify(_, _, _), do: :error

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

  defp valid_not_before?(%{"nbf" => value}, now), do: is_integer(value) and value <= now
  defp valid_not_before?(_, _), do: true
end
