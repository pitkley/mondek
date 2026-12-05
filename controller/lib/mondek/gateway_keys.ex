# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.GatewayKeys do
  @moduledoc false
  use GenServer

  @ttl :timer.minutes(5)
  @refresh_interval :timer.seconds(10)
  @timeout :timer.seconds(2)
  @max_body 65_536

  def start_link(options),
    do: GenServer.start_link(__MODULE__, nil, name: Keyword.get(options, :name, __MODULE__))

  def fetch(url, kid, profile \\ :strict) do
    case fetch_with_reason(url, kid, profile) do
      {:error, _reason} -> :error
      key -> key
    end
  end

  def fetch_with_reason(url, kid, profile) do
    fetch_from(__MODULE__, url, kid, profile)
  end

  def fetch_for_cloudflare_diagnostic(url, kid) do
    fetch_from(Mondek.CloudflareDiagnosticKeys, url, kid, :strict)
  end

  defp fetch_from(server, url, kid, profile) do
    GenServer.call(server, {:fetch, {url, profile}, kid}, @timeout + 500)
  catch
    :exit, _ -> {:error, :jwt_signing_keys_unavailable}
  end

  @impl true
  def init(nil), do: {:ok, nil}

  @impl true
  def handle_call({:fetch, source, kid}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = refresh(state, source, kid, now)

    result =
      case state do
        %{expires_at: expires, keys: keys} when now < expires ->
          case Map.fetch(keys, kid) do
            :error -> {:error, :jwt_signing_key_not_found}
            key -> key
          end

        _ ->
          {:error, :jwt_signing_keys_unavailable}
      end

    {:reply, result, state}
  end

  defp refresh(%{source: source, retry_at: retry_at} = state, source, _, now) when retry_at > now,
    do: state

  defp refresh(%{source: source, expires_at: expires, keys: keys} = state, source, kid, now)
       when expires > now and is_map_key(keys, kid),
       do: state

  defp refresh(previous, {url, profile} = source, _, now) do
    retry_at = now + @refresh_interval

    case load(url, profile) do
      {:ok, keys} -> %{source: source, keys: keys, expires_at: now + @ttl, retry_at: retry_at}
      _ when is_map(previous) and previous.source == source -> %{previous | retry_at: retry_at}
      _ -> %{source: source, keys: %{}, expires_at: now, retry_at: retry_at}
    end
  end

  defp load(url, profile) do
    with {:ok, body} <- read_response(URI.parse(url)),
         {:ok, %{"keys" => keys}} when is_list(keys) and length(keys) in 1..16 <-
           Jason.decode(body),
         decoded = Enum.flat_map(keys, &decode_key(&1, profile)),
         result = Map.new(decoded),
         true <- map_size(result) == length(decoded) and map_size(result) > 0 do
      {:ok, result}
    else
      _ -> :error
    end
  end

  defp read_response(uri) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    scheme = if uri.scheme == "https", do: :https, else: :http
    transport = [timeout: @timeout, send_timeout: @timeout]

    transport =
      if scheme == :https, do: [cacerts: :public_key.cacerts_get()] ++ transport, else: transport

    options = [mode: :passive, protocols: [:http1], transport_opts: transport]

    with {:ok, conn} <- Mint.HTTP.connect(scheme, uri.host, uri.port, options) do
      try do
        with {:ok, conn, ref} <-
               Mint.HTTP.request(
                 conn,
                 "GET",
                 uri.path || "/",
                 [{"accept", "application/json"}],
                 nil
               ) do
          read_chunks(conn, ref, deadline, {[], 0})
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp read_chunks(conn, ref, deadline, acc) do
    timeout = deadline - System.monotonic_time(:millisecond)

    with true <- timeout > 0,
         {:ok, conn, messages} <- Mint.HTTP.recv(conn, 0, timeout) do
      case Enum.reduce_while(messages, acc, &chunk(&1, &2, ref)) do
        {:ok, _} = result -> result
        :error -> :error
        acc -> read_chunks(conn, ref, deadline, acc)
      end
    else
      _ -> :error
    end
  end

  defp chunk({:status, ref, 200}, acc, ref), do: {:cont, acc}
  defp chunk({:headers, ref, _}, acc, ref), do: {:cont, acc}

  defp chunk({:data, ref, data}, {chunks, size}, ref) when size + byte_size(data) <= @max_body,
    do: {:cont, {[data | chunks], size + byte_size(data)}}

  defp chunk({:done, ref}, {chunks, _}, ref),
    do: {:halt, {:ok, IO.iodata_to_binary(Enum.reverse(chunks))}}

  defp chunk(_, _, _), do: {:halt, :error}

  defp decode_key(
         %{
           "kty" => "RSA",
           "kid" => kid,
           "n" => n,
           "e" => e
         } = jwk,
         profile
       )
       when is_binary(kid) and byte_size(kid) in 1..256 and is_binary(n) and is_binary(e) do
    with true <- signing_key?(jwk, "RS256", profile),
         {:ok, modulus} when byte_size(modulus) in 256..512 <-
           Base.url_decode64(n, padding: false),
         {:ok, exponent} when byte_size(exponent) in 1..4 <- Base.url_decode64(e, padding: false),
         m = :binary.decode_unsigned(modulus),
         x = :binary.decode_unsigned(exponent),
         true <- m >= Bitwise.bsl(1, 2047) and rem(m, 2) == 1 and x >= 3 and rem(x, 2) == 1 do
      [{kid, {:RSAPublicKey, m, x}}]
    else
      _ -> []
    end
  end

  defp decode_key(
         %{
           "kty" => "EC",
           "crv" => "P-256",
           "kid" => kid,
           "x" => x,
           "y" => y
         } = jwk,
         :strict
       )
       when is_binary(kid) and byte_size(kid) in 1..256 and is_binary(x) and is_binary(y) do
    with true <- signing_key?(jwk, "ES256", :strict),
         {:ok, <<x::binary-size(32)>>} <- Base.url_decode64(x, padding: false),
         {:ok, <<y::binary-size(32)>>} <- Base.url_decode64(y, padding: false) do
      [{kid, {:p256, <<4, x::binary, y::binary>>}}]
    else
      _ -> []
    end
  end

  defp decode_key(_, _), do: []

  defp signing_key?(jwk, algorithm, :strict),
    do: jwk["alg"] == algorithm and jwk["use"] == "sig"

  defp signing_key?(jwk, algorithm, :oidc) do
    Map.get(jwk, "alg", algorithm) == algorithm and Map.get(jwk, "use", "sig") == "sig" and
      Map.get(jwk, "key_ops", ["verify"]) == ["verify"]
  end
end
