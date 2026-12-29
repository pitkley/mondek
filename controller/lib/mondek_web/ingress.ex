# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.Ingress do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn
  alias Mondek.GatewayAssertion
  alias MondekWeb.CloudflareDenial

  @header "x-mondek-ingress"
  @cloudflare_assertion "cf-access-jwt-assertion"
  @service_denials [
    :service_sub_missing,
    :service_sub_nonempty,
    :service_sub_invalid,
    :service_identity_mismatch,
    :service_audience_unconfigured
  ]
  @runner [
    ~w(control),
    ~w(inventory),
    ~w(inventory urgency-v1),
    ~w(inventory context-v1),
    ~w(observations context-v1),
    ~w(observations),
    ~w(state)
  ]
  @policy_reads ~w(export values)
  @policy_writes ~w(plan apply)
  @git_writes ~w(git-upload-pack git-receive-pack)
  @static Plug.Static.init(
            at: "/",
            from: :mondek,
            gzip: false,
            only: ~w(assets images favicon.ico)
          )

  @impl true
  def init({plug, options}), do: {plug, plug.init(options)}
  def init(plug), do: init({plug, []})

  @impl true
  def call(conn, {plug, options}) do
    conn =
      case Application.fetch_env!(:mondek, :access) do
        :trusted_installation ->
          conn

        %{mode: mode} = config when mode in [:cloudflare, :pomerium, :oidc_gateway] ->
          authorize(conn, config)
      end

    if conn.halted, do: conn, else: plug.call(conn, options)
  end

  defp authorize(conn, config) do
    # Phoenix routes on decoded segments and Bandit removes empty segments. Match
    # that classification, then demand the literal path for machine endpoints.
    segments = Enum.map(conn.path_info, &URI.decode/1)
    path = "/" <> Enum.join(segments, "/")
    canonical? = conn.request_path == path
    surface = surface(segments, conn.method)

    cloudflare_read? =
      config.mode == :cloudflare and conn.method == "GET" and
        match?(["api", "v1" | _], segments) and surface in [:operator, :policy_or_operator]

    ingress =
      if config.mode == :cloudflare and surface == :public, do: nil, else: ingress(conn, config)

    case ingress do
      {:error, status, reason} ->
        denied = deny(conn, status)

        if cloudflare_read? or reason in @service_denials,
          do: CloudflareDenial.log(denied, config, segments, canonical?, reason)

        denied

      {:machine_api, name, operations} ->
        if canonical? and MondekWeb.MachineAPI.allowed?(conn, segments, operations) do
          conn |> delete_req_header(@cloudflare_assertion) |> admit({:machine_api, name})
        else
          denied = deny(conn, 403)

          if config.mode == :cloudflare,
            do: CloudflareDenial.log(denied, config, segments, canonical?, :route_grant_missing)

          denied
        end

      nil when cloudflare_read? ->
        denied = authorize_surface(conn, config, surface, segments, path, nil)
        CloudflareDenial.log(denied, config, segments, canonical?, :assertion_missing)
        denied

      ingress ->
        authorize_surface(conn, config, surface, segments, path, ingress)
    end
  end

  defp authorize_surface(conn, config, surface, segments, path, ingress) do
    case surface do
      :public when conn.request_path == path ->
        public(conn)

      :public ->
        deny(conn, 403)

      :operator when segments == ["live", "websocket"] and conn.request_path != path ->
        deny(conn, 403)

      :operator ->
        operator(conn, config, ingress)

      :denied ->
        deny(conn, 403)

      surface when conn.request_path == path ->
        authenticate(conn, config, surface, ingress)

      _ ->
        deny(conn, 403)
    end
  end

  defp surface(["auth", "signed-out"], "GET"), do: :public
  defp surface(["health"], method) when method in ["GET", "HEAD"], do: :public
  defp surface(["favicon.ico"], method) when method in ["GET", "HEAD"], do: :public

  defp surface([directory | rest], method)
       when directory in ["assets", "images"] and method in ["GET", "HEAD"] do
    if rest != [] and Enum.all?(rest, &Regex.match?(~r/\A[\w.-]+\z/, &1)) and
         Enum.all?(rest, &(&1 not in [".", ".."])) do
      :public
    else
      :denied
    end
  end

  defp surface(["mcp"], _), do: :mcp
  defp surface(["mcp" | _], _), do: :denied
  defp surface(["api", "v1", "runner" | operation], "POST") when operation in @runner, do: :runner

  defp surface(["api", "v1", "runner" | operation], method)
       when operation in @runner and method in ["GET", "HEAD"],
       do: :runner_probe

  defp surface(["api", "v1", "runner" | _], _), do: :denied

  defp surface(["api", "v1", "configuration", "policy", operation], method)
       when (operation in @policy_reads and method in ["GET", "HEAD"]) or
              (operation in @policy_writes and method == "POST"),
       do: :policy_or_operator

  defp surface(["api", "v1", "configuration", "rules", id], "GET") do
    if Regex.match?(~r/\A[\w.-]+\z/, id) and id not in [".", ".."],
      do: :policy_or_operator,
      else: :operator
  end

  defp surface(["configuration.git", "info", "refs"], "GET"), do: :git
  defp surface(["configuration.git", operation], "POST") when operation in @git_writes, do: :git
  defp surface(["configuration.git" | _], _), do: :denied
  defp surface(["__plug__" | _], _), do: :denied
  defp surface(_, _), do: :operator

  defp public(%{request_path: "/auth/signed-out"} = conn),
    do: MondekWeb.OperatorSessionController.signed_out(conn)

  defp public(%{request_path: "/health"} = conn) do
    body = if conn.method == "HEAD", do: "", else: ~s({"status":"ok"})
    conn |> put_resp_content_type("application/json") |> send_resp(200, body) |> halt()
  end

  defp public(conn) do
    case Plug.Static.call(conn, @static) do
      %{halted: true} = conn -> conn
      conn -> deny(conn, 404)
    end
  end

  defp authenticate(conn, _config, :runner_probe, ingress) do
    case ingress do
      :runner -> conn |> put_resp_header("allow", "POST") |> deny(405)
      nil -> deny(conn, 401)
      _ -> deny(conn, 403)
    end
  end

  defp authenticate(conn, config, :policy_or_operator, ingress) do
    case ingress do
      :policy -> admit(conn, :policy)
      ingress -> operator(conn, config, ingress)
    end
  end

  defp authenticate(conn, config, :mcp, ingress) do
    case ingress do
      :mcp -> admit(conn, :mcp)
      :remote_mcp when config.mode == :pomerium -> remote_mcp(conn, config)
      nil -> deny(conn, 401)
      _ -> deny(conn, 403)
    end
  end

  defp authenticate(conn, _config, surface, ingress) do
    case ingress do
      ^surface -> admit(conn, surface)
      nil -> deny(conn, 401)
      _ -> deny(conn, 403)
    end
  end

  defp remote_mcp(conn, config) do
    case GatewayAssertion.from_request(conn, config.provider) do
      {:ok, %{expires: expires}} ->
        if expires > System.system_time(:second) do
          conn
          |> delete_req_header(GatewayAssertion.header(config.provider))
          |> admit(:remote_mcp)
        else
          deny(conn, 403)
        end

      {:error, status} ->
        deny(conn, status)
    end
  end

  defp operator(conn, _config, nil), do: deny(conn, 401)

  defp operator(conn, config, {:operator, assertion}) do
    conn |> admit(:operator) |> MondekWeb.OperatorAccess.call(config, assertion)
  end

  defp operator(conn, %{mode: mode} = config, :operator) when mode != :cloudflare do
    conn |> admit(:operator) |> MondekWeb.OperatorAccess.call(config)
  end

  defp operator(conn, _config, _ingress), do: deny(conn, 403)

  defp ingress(conn, %{mode: :cloudflare} = config) do
    case {get_req_header(conn, @cloudflare_assertion), get_req_header(conn, @header)} do
      {[], _} ->
        hop_ingress(conn, config.tokens)

      {[_], []} ->
        cloudflare_ingress(conn, config)

      {_, []} ->
        {:error, 403, :assertion_header_count_invalid}

      _ ->
        {:error, 403, :conflicting_credentials}
    end
  end

  defp ingress(conn, config), do: hop_ingress(conn, config.tokens)

  defp cloudflare_ingress(conn, config) do
    case GatewayAssertion.from_request_with_reason(conn, config.provider) do
      {:ok, %{service_identity: identity, expires: expires}} ->
        if expires > System.system_time(:second),
          do: cloudflare_grant(config.cloudflare_clients, identity),
          else: {:error, 403, :jwt_timestamps_invalid}

      {:ok, assertion} ->
        {:operator, assertion}

      error ->
        error
    end
  end

  defp cloudflare_grant(clients, {audience, _} = identity) do
    case Map.fetch(clients, identity) do
      {:ok, grant} ->
        grant

      :error ->
        if Enum.any?(clients, fn {{configured, _}, _} -> configured == audience end),
          do: {:error, 403, :service_identity_mismatch},
          else: {:error, 403, :service_audience_unconfigured}
    end
  end

  defp hop_ingress(conn, tokens) do
    with [value] <- get_req_header(conn, @header) do
      Enum.find_value(tokens, fn {surface, token} ->
        if Plug.Crypto.secure_compare(value, token), do: surface
      end)
    else
      _ -> nil
    end
  end

  defp admit(conn, surface) do
    conn |> delete_req_header(@header) |> put_private(:mondek_ingress, surface)
  end

  defp deny(conn, status) do
    conn |> put_resp_header("cache-control", "no-store") |> send_resp(status, "") |> halt()
  end

  def method_override(conn, _) do
    case Application.fetch_env!(:mondek, :access) do
      :trusted_installation -> Plug.MethodOverride.call(conn, [])
      _ -> conn
    end
  end
end
