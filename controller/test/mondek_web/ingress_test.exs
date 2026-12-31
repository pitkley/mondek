# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.IngressTest do
  use ExUnit.Case, async: false

  @origin "http://localhost"
  @tokens Map.new([:operator, :runner, :policy, :git, :mcp], fn surface ->
            {surface,
             Base.url_encode64(:crypto.hash(:sha256, Atom.to_string(surface)), padding: false)}
          end)

  setup do
    previous = Application.fetch_env!(:mondek, :access)

    Application.put_env(:mondek, :access, %{
      mode: :cloudflare,
      tokens: @tokens,
      provider: %{name: "cloudflare", audience: String.duplicate("a", 64)},
      cloudflare_clients: %{}
    })

    on_exit(fn -> Application.put_env(:mondek, :access, previous) end)

    [spec] =
      MondekWeb.Endpoint.config(:adapter).child_specs(MondekWeb.Endpoint,
        otp_app: :mondek,
        http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false]
      )

    listener = start_supervised!(spec)
    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    %{port: port}
  end

  test "notification decision inspection and rescue require operator access", %{port: port} do
    for action <-
          ~w(decisions review-send-now send-now review-provider-withdrawal withdraw-provider),
        surface <- [:runner, :policy, :mcp] do
      assert request(port, "POST", "/api/v1/notification-project/" <> action, hop(surface), "{}") =~
               "HTTP/1.1 403"
    end

    assert request(port, "GET", "/notifications/decisions") =~ "HTTP/1.1 401"
  end

  test "the real listener gates HTTP evidence and the WebSocket handshake", %{port: port} do
    assert request(port, "GET", "/health") =~ "HTTP/1.1 200"
    assert request(port, "GET", "/assets/missing.css") =~ "HTTP/1.1 404"
    assert request(port, "GET", "/images/mondek-favicon.png") =~ "HTTP/1.1 200"
    assert request(port, "GET", "/") =~ "HTTP/1.1 401"
    assert request(port, "GET", "/api/v1/snapshot", hop(:runner)) =~ "HTTP/1.1 403"

    assert request(port, "GET", "/api/v1/snapshot", ["X-Forwarded-User: synthetic"]) =~
             "HTTP/1.1 401"

    assert request(port, "GET", "/live/websocket", websocket()) =~ "HTTP/1.1 401"
    assert request(port, "GET", "/live/websocket", hop(:mcp) ++ websocket()) =~ "HTTP/1.1 403"

    Application.put_env(:mondek, :access, :trusted_installation)
    assert request(port, "GET", "/live/websocket", websocket()) =~ "HTTP/1.1 101"
  end

  test "machine traffic is scoped by path, method and credential", %{port: port} do
    invalid_json = ["Content-Type: application/json", "Content-Length: 1"]

    for path <- [
          "/api/v1/runner/control",
          "/api/v1/runner/inventory/urgency-v1",
          "/api/v1/runner/inventory/context-v1",
          "/api/v1/runner/observations/context-v1"
        ] do
      assert request(port, "POST", path, hop(:runner) ++ invalid_json, "{") =~ "HTTP/1.1 400"
      assert request(port, "GET", path, hop(:runner)) =~ "HTTP/1.1 405"
      assert request(port, "POST", path, hop(:policy) ++ invalid_json, "{") =~ "HTTP/1.1 403"
      assert request(port, "POST", path, hop(:runner) ++ hop(:runner)) =~ "HTTP/1.1 401"
    end

    assert request(port, "POST", "/api/v1/runner/inventory/other", hop(:runner)) =~ "HTTP/1.1 403"
    assert request(port, "POST", "/api/v1/%72unner/control", hop(:runner)) =~ "HTTP/1.1 403"
    assert request(port, "POST", "/api/v1/runner//control", hop(:runner)) =~ "HTTP/1.1 403"

    assert request(
             port,
             "POST",
             "/api/v1/configuration/policy/plan",
             hop(:policy) ++ invalid_json,
             "{"
           ) =~ "HTTP/1.1 400"

    assert request(port, "POST", "/api/v1/configuration/policy/plan", hop(:runner)) =~
             "HTTP/1.1 403"
  end

  test "MCP is gated before its protocol plug", %{port: port} do
    assert request(port, "POST", "/mcp") =~ "HTTP/1.1 401"
    assert request(port, "POST", "/mcp", hop(:operator)) =~ "HTTP/1.1 403"
    assert request(port, "POST", "/mcp", hop(:mcp)) =~ "HTTP/1.1 415"
    assert request(port, "POST", "/mcp", hop(:mcp) ++ ["Origin: #{@origin}"]) =~ "HTTP/1.1 403"
    assert request(port, "GET", "/api/docs", hop(:mcp)) =~ "HTTP/1.1 403"
  end

  test "incomplete and ambiguous hosted configuration fails closed" do
    config = %{"MONDEK_OPERATOR_INGRESS_TOKEN" => @tokens.operator}
    assert Mondek.AccessConfig.load!(%{}, false) == :trusted_installation

    assert_raise RuntimeError, ~r/Hosted access settings require/, fn ->
      Mondek.AccessConfig.load!(config, URI.parse("https://mondek.example.test"))
    end

    assert_raise RuntimeError, ~r/must be trusted_installation/, fn ->
      Mondek.AccessConfig.load!(Map.put(config, "MONDEK_ACCESS_MODE", "clouflare"), nil)
    end

    assert_raise RuntimeError, ~r/OPERATOR_INGRESS_TOKEN is required/, fn ->
      Mondek.AccessConfig.load!(
        %{"MONDEK_ACCESS_MODE" => "pomerium"},
        URI.parse("https://mondek.example.test")
      )
    end

    config = Map.put(config, "MONDEK_ACCESS_MODE", "pomerium")

    assert_raise RuntimeError, ~r/Ingress tokens must be distinct/, fn ->
      Mondek.AccessConfig.load!(
        Map.put(config, "MONDEK_MCP_INGRESS_TOKEN", @tokens.operator),
        URI.parse("https://mondek.example.test")
      )
    end
  end

  test "Cloudflare requires signed machine identities and reserves the browser audience" do
    path = Path.join(System.tmp_dir!(), "mondek-cloudflare-api-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(path) end)
    origin = URI.parse("https://mondek.example.test")
    audience = String.duplicate("a", 64)
    machine_audience = String.duplicate("b", 64)

    settings = %{
      "MONDEK_ACCESS_MODE" => "cloudflare",
      "MONDEK_CLOUDFLARE_ISSUER" => "https://example.cloudflareaccess.com",
      "MONDEK_CLOUDFLARE_AUDIENCE" => audience,
      "MONDEK_RUNNER_INGRESS_TOKEN" => @tokens.runner
    }

    assert %{tokens: %{runner: runner} = tokens, cloudflare_clients: %{}} =
             Mondek.AccessConfig.load!(settings, origin)

    assert runner == @tokens.runner
    refute Map.has_key?(tokens, :operator)

    assert_raise RuntimeError, ~r/Remove MONDEK_OPERATOR_INGRESS_TOKEN/, fn ->
      Mondek.AccessConfig.load!(
        Map.put(settings, "MONDEK_OPERATOR_INGRESS_TOKEN", @tokens.operator),
        origin
      )
    end

    settings = Map.put(settings, "MONDEK_MACHINE_API_CONFIG_FILE", path)
    identity = {machine_audience, "synthetic-reader.access"}

    grant = %{
      name: "reader",
      audience: machine_audience,
      client_id: "synthetic-reader.access",
      operations: ["listHealthIncidents"]
    }

    File.write!(path, Jason.encode!([grant]))
    File.chmod!(path, 0o600)

    assert %{cloudflare_clients: %{^identity => {:machine_api, "reader", _}}} =
             Mondek.AccessConfig.load!(settings, origin)

    for invalid <- [
          %{grant | audience: audience},
          %{grant | audience: "invalid"},
          %{grant | client_id: "display-name"},
          %{grant | operations: ["acknowledge"]},
          Map.put(grant, :token, @tokens.mcp),
          %{name: "reader", token: @tokens.mcp, operations: grant.operations}
        ] do
      File.write!(path, Jason.encode!([invalid]))

      assert_raise RuntimeError, ~r/Each Cloudflare machine API client requires/, fn ->
        Mondek.AccessConfig.load!(settings, origin)
      end
    end

    File.write!(path, Jason.encode!([grant, %{grant | name: "another-reader"}]))

    assert_raise RuntimeError, ~r/audience and client ID pairs must be distinct/, fn ->
      Mondek.AccessConfig.load!(settings, origin)
    end
  end

  test "machine configuration rejects ambiguity and non-GET operations" do
    path = Path.join(System.tmp_dir!(), "mondek-machine-api-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(path) end)
    origin = URI.parse("https://mondek.example.test")

    settings = %{
      "MONDEK_ACCESS_MODE" => "pomerium",
      "MONDEK_OPERATOR_INGRESS_TOKEN" => @tokens.operator,
      "MONDEK_MACHINE_API_CONFIG_FILE" => path
    }

    grant = %{name: "reader", token: @tokens.mcp, operations: ["listHealthIncidents"]}
    File.write!(path, Jason.encode!([grant]))
    File.chmod!(path, 0o644)

    assert_raise RuntimeError, ~r/private readable JSON/, fn ->
      Mondek.AccessConfig.load!(settings, origin)
    end

    File.chmod!(path, 0o600)
    assert %{tokens: tokens} = Mondek.AccessConfig.load!(settings, origin)

    assert Enum.any?(tokens, fn
             {{:machine_api, "reader", _}, token} -> token == @tokens.mcp
             _ -> false
           end)

    assert_raise RuntimeError, ~r/Ingress tokens must be distinct/, fn ->
      Mondek.AccessConfig.load!(
        Map.put(settings, "MONDEK_MCP_INGRESS_TOKEN", @tokens.mcp),
        origin
      )
    end

    for operations <- [
          [],
          ["acknowledge"],
          ["health"],
          ["show"],
          ["*"],
          ["listHealthIncidents", "listHealthIncidents"]
        ] do
      File.write!(path, Jason.encode!([%{grant | operations: operations}]))

      assert_raise RuntimeError, ~r/distinct GET operation IDs/, fn ->
        Mondek.AccessConfig.load!(settings, origin)
      end
    end

    File.write!(path, Jason.encode!([grant, %{grant | token: @tokens.git}]))

    assert_raise RuntimeError, ~r/Machine API client names must be distinct/, fn ->
      Mondek.AccessConfig.load!(settings, origin)
    end

    assert_raise RuntimeError, ~r/Hosted access settings require/, fn ->
      Mondek.AccessConfig.load!(%{"MONDEK_MACHINE_API_CONFIG_FILE" => path}, origin)
    end
  end

  test "OIDC gateway settings require explicit HTTPS authorities and client audience" do
    public = URI.parse("https://mondek.example.test")

    settings = %{
      "MONDEK_ACCESS_MODE" => "oidc_gateway",
      "MONDEK_OPERATOR_INGRESS_TOKEN" => @tokens.operator,
      "MONDEK_OIDC_ISSUER" => "https://identity.example.test/oidc/",
      "MONDEK_OIDC_CLIENT_ID" => "mondek-browser",
      "MONDEK_OIDC_JWKS_URL" => "https://identity.example.test/keys"
    }

    assert %{
             provider: %{
               issuer: "https://identity.example.test/oidc/",
               audience: "mondek-browser"
             }
           } =
             Mondek.AccessConfig.load!(settings, public)

    for {name, invalid} <- [
          {"MONDEK_OIDC_ISSUER", "http://identity.example.test/oidc"},
          {"MONDEK_OIDC_ISSUER", "https://identity.example.test/oidc#realm"},
          {"MONDEK_OIDC_JWKS_URL", "https://operator@identity.example.test/keys"},
          {"MONDEK_OIDC_JWKS_URL", "https://identity.example.test/keys?query=key"},
          {"MONDEK_OIDC_CLIENT_ID", ""}
        ] do
      assert_raise RuntimeError, Regex.compile!(name), fn ->
        Mondek.AccessConfig.load!(Map.put(settings, name, invalid), public)
      end
    end

    assert_raise RuntimeError, ~r/OIDC settings require/, fn ->
      Mondek.AccessConfig.load!(Map.put(settings, "MONDEK_ACCESS_MODE", "pomerium"), public)
    end

    assert_raise RuntimeError, ~r/Remote MCP ingress requires/, fn ->
      Mondek.AccessConfig.load!(
        Map.put(settings, "MONDEK_REMOTE_MCP_INGRESS_TOKEN", @tokens.mcp),
        public
      )
    end
  end

  defp hop(surface), do: ["X-Mondek-Ingress: #{@tokens[surface]}"]

  defp websocket do
    [
      "Origin: #{@origin}",
      "Connection: Upgrade",
      "Upgrade: websocket",
      "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
    ]
  end

  defp request(port, method, path, headers \\ [], body \\ "") do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)
    headers = ["#{method} #{path} HTTP/1.1", "Host: localhost", "Connection: close" | headers]
    :ok = :gen_tcp.send(socket, [Enum.join(headers, "\r\n"), "\r\n\r\n", body])
    {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
    :ok = :gen_tcp.close(socket)
    response
  end
end
