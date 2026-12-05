# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OperatorAccess do
  @moduledoc false
  import Plug.Conn
  alias Mondek.{GatewayAssertion, OperatorSessions}
  alias MondekWeb.{Endpoint, Router, RuntimeSession}

  @header "cf-access-jwt-assertion"
  @session_key "operator_token"

  def call(conn, config) do
    with :ok <- check_origin(conn, config.origin),
         :ok <- check_session_cookie(conn),
         {:ok, assertion} <- assertion(conn, config) do
      conn
      |> delete_req_header(@header)
      |> Map.replace!(:secret_key_base, Endpoint.config(:secret_key_base))
      |> RuntimeSession.call(RuntimeSession.init(Endpoint.session_options()))
      |> fetch_session()
      |> admit(assertion, config)
    else
      {:error, status} -> deny(conn, status)
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> deny(conn, 503)
  end

  defp assertion(conn, %{provider: provider}) do
    case get_req_header(conn, @header) do
      [] ->
        {:error, 401}

      [token] ->
        case GatewayAssertion.verify(token, provider) do
          {:ok, _} = proof -> proof
          :error -> {:error, 403}
        end

      _ ->
        {:error, 403}
    end
  end

  defp admit(conn, assertion, config) do
    token = get_session(conn, @session_key)
    current = OperatorSessions.find(token, config.version)

    cond do
      current && OperatorSessions.same_principal?(current, assertion) ->
        allow(conn, current, assertion)

      navigation?(conn) ->
        {session, token} = OperatorSessions.rotate(token, assertion, config.version)

        conn
        |> configure_session(renew: true)
        |> clear_session()
        |> put_session(@session_key, token)
        |> allow(session, assertion)

      current ->
        deny(conn, 403)

      true ->
        deny(conn, 401)
    end
  end

  defp allow(conn, session, assertion) do
    cutoff = min(session.expires, assertion.expires)

    if cutoff > System.system_time(:second) and csrf_ok?(conn) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_private(:mondek_operator, {session.id, cutoff})
      |> assign(:operator_actor, OperatorSessions.actor(session))
    else
      deny(conn, 403)
    end
  end

  defp csrf_ok?(%{method: method, path_info: [head | _]} = conn)
       when method not in ["GET", "HEAD", "OPTIONS"] do
    if URI.decode(head) == "api" do
      case get_req_header(conn, "x-csrf-token") do
        [token] ->
          Plug.CSRFProtection.valid_state_and_csrf_token?(get_session(conn, "_csrf_token"), token)

        _ ->
          false
      end
    else
      true
    end
  end

  defp csrf_ok?(_), do: true

  defp navigation?(%{method: "GET"} = conn) do
    with true <- get_req_header(conn, "sec-fetch-mode") in [[], ["navigate"]],
         true <- Enum.any?(get_req_header(conn, "accept"), &String.contains?(&1, "text/html")),
         %{pipe_through: pipelines} <-
           Phoenix.Router.route_info(Router, "GET", conn.path_info, conn.host) do
      :browser in pipelines
    else
      _ -> false
    end
  end

  defp navigation?(_), do: false

  defp check_origin(conn, origin) do
    received = get_req_header(conn, "origin")
    host = URI.parse(origin).host

    origin_ok? =
      received == [origin] or (received == [] and conn.path_info != ["live", "websocket"])

    if conn.host == host and origin_ok?, do: :ok, else: {:error, 403}
  end

  defp check_session_cookie(conn) do
    cookie_key = Endpoint.session_options()[:key]

    count =
      for header <- get_req_header(conn, "cookie"),
          pair <- :binary.split(header, ";", [:global]),
          [name, _] <- [:binary.split(pair, "=")],
          String.trim(name) == cookie_key,
          reduce: 0 do
        count -> count + 1
      end

    if count <= 1, do: :ok, else: {:error, 403}
  end

  defp deny(conn, status) do
    conn |> put_resp_header("cache-control", "no-store") |> send_resp(status, "") |> halt()
  end

  def operator_actor(%{assigns: %{operator_actor: actor}}), do: actor
  def operator_actor(%{private: %{mondek_ingress: :policy}}), do: "Policy automation"
  def operator_actor(_), do: "Local operator"

  def logout(conn) do
    OperatorSessions.revoke(get_session(conn, @session_key))
    conn |> configure_session(drop: true) |> Phoenix.Controller.redirect(to: "/auth/signed-out")
  end
end
