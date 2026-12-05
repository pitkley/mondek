# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OperatorAuthTest do
  use Mondek.DataCase, async: false
  import Bitwise
  alias Mondek.{OperatorSessions, Repo}

  @origin "http://localhost"
  @issuer "https://identity.example.test"
  @audience String.duplicate("a", 64)
  @service_audience String.duplicate("b", 64)
  @incident_client "synthetic-incident-reader.access"
  @result_client "synthetic-result-reader.access"
  @hop Base.url_encode64(:crypto.hash(:sha256, "synthetic-operator-ingress"), padding: false)
  @policy_hop Base.url_encode64(:crypto.hash(:sha256, "synthetic-policy-ingress"), padding: false)
  @mcp_hop Base.url_encode64(:crypto.hash(:sha256, "synthetic-mcp-ingress"), padding: false)

  defmodule DenialLogHandler do
    def log(%{msg: {:report, %{event: :cloudflare_machine_auth_denied} = event}}, %{
          config: %{test: test}
        }) do
      send(test, {:cloudflare_denial, event})
    end

    def log(_, _), do: :ok
  end

  setup_all do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    {:RSAPrivateKey, _, modulus, public_exponent, _, _, _, _, _, _, _} = key

    jwks =
      Jason.encode!(%{
        keys: [
          %{
            kty: "RSA",
            alg: "RS256",
            use: "sig",
            kid: "synthetic-key",
            n: Base.url_encode64(:binary.encode_unsigned(modulus), padding: false),
            e: Base.url_encode64(:binary.encode_unsigned(public_exponent), padding: false)
          }
        ]
      })

    %{key: key, jwks: jwks}
  end

  setup %{jwks: jwks, key: key} do
    Repo.delete_all(OperatorSessions)

    keys =
      listener(
        {fn conn, _ ->
           case conn.request_path do
             "/cdn-cgi/access/certs" ->
               Plug.Conn.send_resp(conn, 200, jwks)

             "/oidc/keys" ->
               %{"keys" => [key]} = Jason.decode!(jwks)
               jwks = Jason.encode!(%{keys: [Map.drop(key, ["alg", "use"])]})
               Plug.Conn.send_resp(conn, 200, jwks)

             "/oversized" ->
               Plug.Conn.send_resp(conn, 200, String.duplicate("x", 70_000))

             "/partial" ->
               Plug.Conn.send_resp(conn, 206, jwks)

             "/non-success" ->
               Plug.Conn.send_resp(conn, 500, jwks)

             "/redirect" ->
               conn
               |> Plug.Conn.put_resp_header("location", "/cdn-cgi/access/certs")
               |> Plug.Conn.send_resp(302, "")
           end
         end, []}
      )

    config = %{
      mode: :cloudflare,
      origin: @origin,
      version: :crypto.hash(:sha256, "synthetic-config"),
      provider: %{
        name: "cloudflare",
        algorithm: "RS256",
        issuer: @issuer,
        audience: @audience,
        jwks_url: "http://127.0.0.1:#{keys}/cdn-cgi/access/certs"
      },
      tokens: %{mcp: @mcp_hop, policy: @policy_hop},
      cloudflare_clients: %{}
    }

    previous = Application.fetch_env!(:mondek, :access)
    deployment = Application.fetch_env!(:mondek, :deployment_mode)
    Application.put_env(:mondek, :access, config)
    Application.put_env(:mondek, :deployment_mode, true)

    on_exit(fn ->
      Application.put_env(:mondek, :access, previous)
      Application.put_env(:mondek, :deployment_mode, deployment)
    end)

    [spec] =
      MondekWeb.Endpoint.config(:adapter).child_specs(MondekWeb.Endpoint,
        otp_app: :mondek,
        http: [ip: {127, 0, 0, 1}, port: 0, startup_log: false]
      )

    origin = port(start_supervised!(spec))
    gateway = test_gateway(origin, key)
    %{gateway: gateway, origin: origin, provider: config.provider, keys: keys, key: key}
  end

  test "trusted browser navigation establishes a session and protects API and LiveView", %{
    gateway: gateway,
    origin: origin,
    key: key
  } do
    assert {401, _, _} = http(gateway, "GET", "/guide", [])
    assert {401, _, _} = http(gateway, "GET", "/api/v1/snapshot", alice())
    assert {401, _, _} = http(origin, "GET", "/guide", alice() ++ html())
    assert {401, _, _} = http(origin, "GET", "/guide", ["X-Mondek-Ingress: #{@hop}"] ++ html())
    assert {200, _, _} = http(origin, "GET", "/health", ["Cf-Access-Jwt-Assertion: forged"])

    assert {403, _, _} =
             http(
               origin,
               "GET",
               "/guide",
               ["X-Mondek-Ingress: #{@hop}", "Cf-Access-Jwt-Assertion: #{signed(key, "alice")}"] ++
                 html()
             )

    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("wrong-audience") ++ html())
    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("wrong-signature") ++ html())
    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("service") ++ html())
    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("expired") ++ html())
    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("future") ++ html())
    assert {403, _, _} = http(gateway, "GET", "/guide", synthetic("repeated") ++ html())

    assert {401, _, _} =
             http(
               gateway,
               "GET",
               "/guide",
               html() ++ ["X-Mondek-Ingress: #{@hop}", "Cf-Access-Jwt-Assertion: forged"]
             )

    browser = sign_in(gateway)

    assert {200, _, _} =
             http(
               gateway,
               "GET",
               "/api/v1/snapshot",
               synthetic("alice-scalar") ++ cookies(browser)
             )

    assert {403, _, _} =
             http(gateway, "GET", "/api/v1/snapshot", synthetic("bob") ++ cookies(browser))

    assert {403, _, _} =
             http(
               gateway,
               "GET",
               "/api/v1/snapshot",
               alice() ++ cookies(browser) ++ cookies(browser)
             )

    assert {403, _, _} =
             http(
               gateway,
               "GET",
               "/api/v1/snapshot",
               alice() ++ ["Cookie: #{browser.cookie}; #{browser.cookie}"]
             )

    assert {403, _, _} =
             http(
               gateway,
               "GET",
               "/api/v1/snapshot",
               alice() ++ cookies(browser) ++ ["Origin: https://unrelated.example.test"]
             )

    assert {401, _, _} = http(gateway, "GET", "/api/v1/snapshot", cookies(browser))
    assert {403, _, _} = http(gateway, "POST", "/mcp", alice() ++ cookies(browser))

    assert {401, _} = upgrade(gateway, browser, [])
    assert {403, _} = upgrade(gateway, browser, synthetic("bob"))
    assert {403, _} = upgrade(gateway, %{browser | csrf: "invalid"}, alice())
    assert {101, live} = upgrade(gateway, browser, alice())
    assert ["1", "1", _, "phx_reply", %{"status" => "ok"}] = join(live, browser)

    replacement = sign_in(gateway, synthetic("bob") ++ cookies(browser))
    assert replacement.cookie != browser.cookie
    assert_closed(live)
    assert {401, _} = upgrade(gateway, browser, alice())
    assert {101, mismatched} = upgrade(gateway, replacement, synthetic("bob"))
    assert ["1", "1", _, "phx_reply", %{"status" => "error"}] = join(mismatched, browser)
    :gen_tcp.close(mismatched)
  end

  test "real listener attributes mutations, requires CSRF and disconnects on logout", %{
    gateway: gateway
  } do
    connect()
    ingest(measurement("CRIT"))
    incident = Repo.one!(Incident)
    path = "/api/v1/incidents/health/#{incident.id}/acknowledge"

    browser = sign_in(gateway)
    headers = alice() ++ cookies(browser) ++ ["Content-Type: application/json"]

    body =
      Jason.encode!(%{
        mode: "until_incident_ends",
        revision: 0,
        attention_revision: incident.attention_revision,
        note: "Synthetic review"
      })

    assert {403, _, _} = http(gateway, "POST", path, headers, body)

    assert {403, _, _} =
             http(gateway, "POST", String.replace_prefix(path, "/api", "/%61pi"), headers, body)

    assert {200, _, _} =
             http(
               gateway,
               "POST",
               path,
               headers ++ ["X-CSRF-Token: #{browser.csrf}", "X-Operator-Actor: untrusted"],
               body
             )

    assert Repo.get!(Incident, incident.id).acknowledged_by == alice_actor()

    assert {101, one} = upgrade(gateway, browser, alice())
    assert {101, two} = upgrade(gateway, browser, alice())
    assert [_, _, _, "phx_reply", %{"status" => "ok"}] = join(one, browser)

    assert {403, _, _} =
             http(
               gateway,
               "POST",
               "/auth/logout",
               alice() ++ cookies(browser) ++ ["Content-Type: application/x-www-form-urlencoded"],
               ""
             )

    assert {302, _, _} =
             http(
               gateway,
               "POST",
               "/auth/logout",
               alice() ++ cookies(browser) ++ ["Content-Type: application/x-www-form-urlencoded"],
               URI.encode_query(%{"_csrf_token" => browser.csrf})
             )

    assert_closed(one)
    assert_closed(two)
    assert Repo.aggregate(OperatorSessions, :count) == 0
    assert {401, _} = upgrade(gateway, browser, alice())
    assert {401, _, _} = http(gateway, "GET", "/api/v1/snapshot", alice() ++ cookies(browser))
  end

  test "shared policy routes record the verified operator or private automation actor", %{
    gateway: gateway
  } do
    browser = sign_in(gateway)

    fixture = Repo.get!(Assignment, "10000000-0000-4000-8000-000000000001")

    assignment =
      fixture
      |> Ecto.Changeset.change(
        parameter_contract: "synthetic.capacity.v1",
        parameter_schema_fingerprint:
          Mondek.Parameters.schema_fingerprint(fixture.parameter_schema)
      )
      |> Repo.update!()

    manifest = %{
      "version" => 1,
      "project" => "synthetic-policy",
      "rules" => [
        %{
          "key" => "capacity",
          "name" => "Synthetic policy rule",
          "source_id" => assignment.source_id,
          "parameter_contract" => assignment.parameter_contract,
          "params" => Map.put(assignment.params, "warn_percent", 75)
        }
      ]
    }

    content = ["Content-Type: application/json"]
    browser_headers = alice() ++ cookies(browser) ++ content ++ ["X-CSRF-Token: #{browser.csrf}"]

    for {headers, threshold, actor} <- [
          {browser_headers, 75, alice_actor()},
          {synthetic("policy-agent") ++ content, 76, "Policy automation"}
        ] do
      [rule] = manifest["rules"]
      proposal = %{manifest | "rules" => [put_in(rule, ["params", "warn_percent"], threshold)]}
      {:ok, %{head: head}} = Mondek.ConfigurationRepository.read_state()
      {:ok, plan} = Mondek.ConfigurationPolicy.plan(proposal, head)
      request = Jason.encode!(%{manifest: plan["manifest"], review_token: plan["review_token"]})

      assert {200, _, _} =
               http(gateway, "POST", "/api/v1/configuration/policy/apply", headers, request)

      assert [%{channel: "policy", actor: ^actor} | _] = Mondek.ConfigurationRepository.history()
    end
  end

  test "upgrade proof expires independently of the browser session", %{gateway: gateway} do
    browser = sign_in(gateway)
    assert {101, short} = upgrade(gateway, browser, synthetic("short"))
    assert {101, long} = upgrade(gateway, browser, alice())
    assert [_, _, _, "phx_reply", %{"status" => "ok"}] = join(short, browser)
    assert_closed(short, 4_000)
    assert [_, _, _, "phx_reply", %{"status" => "ok"}] = join(long, browser)

    Repo.update_all(from(s in OperatorSessions), set: [expires: System.system_time(:second)])
    assert {401, _} = upgrade(gateway, browser, alice())
    assert_closed(long, 6_000)
  end

  test "signed Cloudflare service identities only reach their configured reads", %{
    gateway: gateway,
    origin: origin,
    key: key
  } do
    config = Application.fetch_env!(:mondek, :access)
    grants_path = Path.join(System.tmp_dir!(), "mondek-machine-api-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(grants_path) end)

    incident_grant = %{
      name: "incident-display",
      audience: @service_audience,
      client_id: @incident_client,
      operations:
        ~w(listHealthIncidents getHealthIncident listMonitoringLossIncidents getMonitoringLossIncident)
    }

    result_grant = %{
      name: "result-reader",
      audience: @service_audience,
      client_id: @result_client,
      operations: ["listResults", "policy_export"]
    }

    File.write!(grants_path, Jason.encode!([incident_grant, result_grant]))
    File.chmod!(grants_path, 0o600)
    grants = MondekWeb.MachineAPI.load!(grants_path, {:cloudflare, @audience})
    Application.put_env(:mondek, :access, %{config | cloudflare_clients: grants})

    connect()
    ingest(measurement("CRIT"))
    incident = Repo.one!(Incident)

    loss =
      Repo.insert!(%Mondek.MonitoringIncident{
        scope_key: "coverage:synthetic",
        scope_kind: "coverage",
        source_id: "synthetic",
        label: "Synthetic loss",
        opened_at: at(),
        member_count: 1
      })

    browser = sign_in(gateway)
    reader = synthetic("incident-reader")
    health = "/api/v1/incidents/health"
    monitoring_loss = "/api/v1/incidents/monitoring-loss"

    for path <- [
          health <> "?status=open",
          health <> "/" <> incident.id,
          monitoring_loss <> "?status=open",
          monitoring_loss <> "/" <> loss.id
        ] do
      assert {200, _, json} = http(gateway, "GET", path, reader)
      assert %{"data" => _} = Jason.decode!(json)
      assert {200, _, _} = http(gateway, "GET", path, alice() ++ cookies(browser))
      assert {403, _, _} = http(gateway, "GET", path, synthetic("result-reader"))
    end

    assert {200, _, _} = http(gateway, "GET", "/api/v1/results", synthetic("result-reader"))
    export = "/api/v1/configuration/policy/export?project=synthetic"
    assert {200, _, _} = http(gateway, "GET", export, synthetic("result-reader"))
    assert {200, _, _} = http(gateway, "GET", export, synthetic("policy-agent"))
    assert {403, _, _} = http(gateway, "GET", export, reader)
    assert {403, _, _} = http(gateway, "HEAD", health, reader)
    assert {401, _, _} = http(gateway, "GET", health, [])
    assert {401, _, _} = http(gateway, "GET", health, alice())

    assert {401, _, _} =
             http(origin, "GET", health, [
               "CF-Access-Client-Id: #{@incident_client}",
               "X-Mondek-Ingress: #{@hop}"
             ])

    for identity <-
          ~w(service-wrong-audience service-wrong-client service-wrong-issuer service-wrong-signature service-with-user service-expired service-multi-aud user-machine-aud) do
      assert {403, _, _} = http(gateway, "GET", health, synthetic(identity))
    end

    proof = "Cf-Access-Jwt-Assertion: #{signed(key, "incident-reader")}"
    assert {403, _, _} = http(origin, "GET", health, [proof, proof])
    assert {403, _, _} = http(origin, "GET", health, [proof, "X-Mondek-Ingress: #{@mcp_hop}"])
    assert {403, _, _} = http(origin, "POST", "/mcp", [proof, "X-Mondek-Ingress: #{@mcp_hop}"])

    for path <- [
          "/api/v1/results",
          "/api/v1/snapshot",
          "/api/docs",
          "/guide",
          "/mcp",
          "/configuration.git/info/refs",
          "/api/v1/incidents//health",
          "/api/v1/incidents/%68ealth"
        ] do
      assert {403, _, _} = http(gateway, "GET", path, reader ++ cookies(browser))
    end

    assert {403, _, _} =
             http(gateway, "POST", health <> "/" <> incident.id <> "/acknowledge", reader)

    assert {403, _, _} = http(gateway, "POST", "/api/v1/runner/control", reader)
    assert {403, _} = upgrade(gateway, browser, reader)
    assert Repo.get!(Incident, incident.id).acknowledgement_revision == 0

    File.write!(grants_path, Jason.encode!([result_grant]))
    grants = MondekWeb.MachineAPI.load!(grants_path, {:cloudflare, @audience})
    Application.put_env(:mondek, :access, %{config | cloudflare_clients: grants})
    assert {403, _, _} = http(gateway, "GET", health, reader)
    assert {200, _, _} = http(gateway, "GET", "/api/v1/results", synthetic("result-reader"))
  end

  test "the private gateway preserves read-only MCP without operator access", %{gateway: gateway} do
    headers =
      synthetic("mcp-client") ++
        [
          "Content-Type: application/json",
          "Accept: application/json, text/event-stream"
        ]

    init = %{
      protocolVersion: "2025-11-25",
      capabilities: %{},
      clientInfo: %{name: "synthetic-test", version: "1"}
    }

    assert %{"serverInfo" => %{"name" => "mondek"}} = mcp(gateway, headers, "initialize", init)
    headers = headers ++ ["MCP-Protocol-Version: 2025-11-25"]
    assert %{"tools" => tools} = mcp(gateway, headers, "tools/list", %{})
    assert Enum.any?(tools, &(&1["name"] == "list_cases"))

    assert %{"isError" => false, "structuredContent" => %{}} =
             mcp(gateway, headers, "tools/call", %{name: "list_cases", arguments: %{}})

    assert {405, _, _} = http(gateway, "GET", "/mcp", headers)
    assert {403, _, _} = http(gateway, "POST", "/mcp", headers ++ ["Origin: #{@origin}"])
    assert {403, _, _} = http(gateway, "GET", "/guide", headers ++ html())
    assert {403, _, _} = http(gateway, "GET", "/api/v1/snapshot", headers)
    assert {403, _, _} = http(gateway, "POST", "/api/v1/runner/control", headers)
    assert {403, _, _} = http(gateway, "POST", "/%6dcp", headers)
  end

  test "Cloudflare machine denials log a fixed reason and a safe Ray ID", %{
    origin: origin,
    key: key,
    keys: keys
  } do
    capture_denials()
    config = Application.fetch_env!(:mondek, :access)
    grant = {:machine_api, "synthetic-client", MapSet.new()}
    clients = %{{@service_audience, @incident_client} => grant}
    Application.put_env(:mondek, :access, %{config | cloudflare_clients: clients})

    path = "/api/v1/incidents/health"
    ray = "0123456789abcdef-TST"

    test_cases = [
      {nil, 401, :assertion_missing},
      {"malformed", 403, :jwt_format_invalid},
      {"service-wrong-algorithm", 403, :jwt_header_invalid},
      {"service-wrong-issuer", 403, :jwt_issuer_invalid},
      {"service-wrong-type", 403, :cloudflare_type_invalid},
      {"service-missing-aud", 403, :cloudflare_aud_invalid},
      {"service-empty-aud", 403, :cloudflare_aud_invalid},
      {"service-empty-aud-string", 403, :cloudflare_aud_invalid},
      {"service-number-aud", 403, :cloudflare_aud_invalid},
      {"service-multi-aud", 403, :cloudflare_aud_invalid},
      {"service-missing-common-name", 403, :cloudflare_common_name_invalid},
      {"service-invalid-common-name", 403, :cloudflare_common_name_invalid},
      {"service-expired", 403, :jwt_timestamps_invalid},
      {"service-missing-exp", 403, :jwt_timestamps_invalid},
      {"service-unknown-key", 403, :jwt_signing_key_not_found},
      {"service-wrong-signature", 403, :jwt_signature_invalid},
      {"service-missing-sub-wrong-signature", 403, :jwt_signature_invalid},
      {"service-missing-sub", 403, :service_sub_missing},
      {"service-with-user", 403, :service_sub_nonempty},
      {"service-null-sub", 403, :service_sub_invalid},
      {"service-wrong-audience", 403, :service_audience_unconfigured},
      {"service-unconfigured-audience", 403, :service_audience_unconfigured},
      {"service-wrong-client", 403, :service_identity_mismatch},
      {"incident-reader", 403, :route_grant_missing}
    ]

    for {identity, status, reason} <- test_cases do
      token =
        if identity == "malformed", do: "synthetic-invalid-token", else: signed(key, identity)

      headers = ["Cf-Ray: #{ray}"]
      headers = if identity, do: ["Cf-Access-Jwt-Assertion: #{token}" | headers], else: headers

      {{^status, response_headers, ""}, log} =
        capture_denial_log(fn -> http(origin, "GET", path, headers) end)

      assert response_headers =~ "cache-control: no-store"
      assert log =~ "cloudflare_machine_auth_denied"
      assert log =~ "reason: :#{reason}"
      assert log =~ ray
      refute log =~ token
      refute log =~ @incident_client
      refute log =~ "synthetic-alice"
      refute log =~ "synthetic-unknown-key"
      refute log =~ "synthetic-non-app"
      refute log =~ "https://unrelated.example.test"
      refute log =~ path
    end

    token = signed(key, "incident-reader")
    assertion = "Cf-Access-Jwt-Assertion: #{token}"
    hop = "X-Mondek-Ingress: #{@mcp_hop}"

    {{403, _, ""}, log} =
      capture_denial_log(fn -> http(origin, "GET", path, [assertion, hop, "Cf-Ray: #{ray}"]) end)

    assert log =~ "conflicting_credentials"
    refute log =~ @mcp_hop
    refute log =~ token

    for assertions <- [[assertion, assertion], ["#{assertion}, #{token}"]] do
      {{403, _, ""}, log} =
        capture_denial_log(fn -> http(origin, "GET", path, ["Cf-Ray: #{ray}" | assertions]) end)

      assert log =~ "assertion_header_count_invalid"
      assert log =~ ray
      refute log =~ token
    end

    for ray_headers <- [["Cf-Ray: synthetic-secret"], ["Cf-Ray: #{ray}", "Cf-Ray: #{ray}"]] do
      {{403, _, ""}, log} =
        capture_denial_log(fn -> http(origin, "GET", path, [assertion | ray_headers]) end)

      assert log =~ "route_grant_missing"
      refute log =~ "synthetic-secret"
      refute log =~ ray
    end

    offline_provider = %{config.provider | jwks_url: "http://127.0.0.1:#{keys}/non-success"}
    access = Application.fetch_env!(:mondek, :access)
    Application.put_env(:mondek, :access, %{access | provider: offline_provider})

    {{403, _, ""}, log} =
      capture_denial_log(fn -> http(origin, "GET", path, [assertion, "Cf-Ray: #{ray}"]) end)

    assert log =~ "jwt_signing_keys_unavailable"
    assert log =~ ray
    refute log =~ token
    refute log =~ offline_provider.jwks_url
  end

  test "Cloudflare audience diagnostics are bounded and independent of authorization", %{
    origin: origin,
    key: key
  } do
    capture_denials()

    previous_revision = System.get_env("MONDEK_BUILD_REVISION")
    revision = String.duplicate("d", 40)
    System.put_env("MONDEK_BUILD_REVISION", revision)

    on_exit(fn ->
      if previous_revision,
        do: System.put_env("MONDEK_BUILD_REVISION", previous_revision),
        else: System.delete_env("MONDEK_BUILD_REVISION")
    end)

    path = "/api/v1/incidents/health"
    ray = "0123456789abcdef-TST"
    config = Application.fetch_env!(:mondek, :access)

    %{route: route, plug: controller, plug_opts: action} =
      Phoenix.Router.route_info(MondekWeb.Router, "GET", path, "localhost")

    access = {:machine_api, "synthetic-client", MapSet.new([{route, controller, action}])}
    clients = %{{@service_audience, @incident_client} => access}
    Application.put_env(:mondek, :access, %{config | cloudflare_clients: clients})

    now = System.system_time(:second)

    service = %{
      "aud" => [@service_audience],
      "type" => "app",
      "common_name" => @incident_client,
      "sub" => "",
      "iss" => @issuer,
      "iat" => now - 60,
      "exp" => now + 60,
      "unlisted_claim" => "synthetic-unlisted-secret"
    }

    send_request = fn claims, valid?, request_path ->
      jwt = sign_assertion(key, claims, "RS256", "synthetic-key", valid?)

      result =
        http(origin, "GET", request_path, ["Cf-Ray: #{ray}", "Cf-Access-Jwt-Assertion: #{jwt}"])

      {result, jwt}
    end

    scalar = Map.put(service, "aud", @service_audience)

    for claims <- [service, scalar],
        do: assert({{200, _, _}, _jwt} = send_request.(claims, true, path))

    refute_receive {:cloudflare_denial, _}
    assert {{403, _, ""}, _jwt} = send_request.(scalar, false, path)

    assert_receive {:cloudflare_denial,
                    %{reason: :jwt_signature_invalid, signature_verified: false}}

    authorization_cache = :sys.get_state(Mondek.GatewayKeys)

    first_four = for letter <- ~w(c d e f), do: String.duplicate(letter, 64)
    audiences = first_four ++ [@audience, @service_audience]
    different_audience = hd(first_four)

    for {claims, request_path, reason, shape, count, values, operator?, machine?, granted?,
         route_check} <- [
          {Map.put(scalar, "aud", different_audience), path, :service_audience_unconfigured,
           :string, nil, [different_audience], false, false, false, :skipped},
          {Map.put(scalar, "common_name", @result_client), path, :service_identity_mismatch,
           :string, nil, [@service_audience], false, true, false, :skipped},
          {scalar, "/api/v1/results", :route_grant_missing, :string, nil, [@service_audience],
           false, true, true, :failed},
          {service, "/api/v1/results", :route_grant_missing, :array, 1, [@service_audience],
           false, true, true, :failed},
          {Map.put(service, "aud", audiences), path, :cloudflare_aud_invalid, :array, 6,
           first_four, true, true, true, :passed},
          {Map.delete(service, "aud"), path, :cloudflare_aud_invalid, :missing, nil, [], false,
           false, false, :skipped}
        ] do
      assert {{403, _, ""}, jwt} = send_request.(claims, true, request_path)
      assert_receive {:cloudflare_denial, event}

      if reason == :cloudflare_aud_invalid,
        do: assert(:sys.get_state(Mondek.GatewayKeys) == authorization_cache)

      assert event == %{
               event: :cloudflare_machine_auth_denied,
               cf_ray: ray,
               reason: reason,
               build: %{version: to_string(Application.spec(:mondek, :vsn)), revision: revision},
               assertion_header_count: 1,
               signature_verified: true,
               claims_verified: true,
               checks: %{
                 jwt_format: :passed,
                 header: :passed,
                 issuer: :passed,
                 timestamps: :passed,
                 signing_key: :passed,
                 signature: :passed,
                 type: :passed,
                 route_grant: route_check
               },
               aud: %{
                 shape: shape,
                 array_count: count,
                 values: values,
                 values_truncated: count == 6,
                 values_redacted: false,
                 malformed_entries: [],
                 malformed_entries_truncated: false,
                 operator_aud_present: operator?,
                 machine_aud_present: machine?,
                 exact_grant_match: granted?
               },
               common_name: %{present: true, type: :string},
               sub: %{present: true, type: :string, empty: true}
             }

      refute inspect(event) =~ jwt
    end

    malformed = ["synthetic-malformed", 42, true, %{"nested" => "synthetic-extra"}, nil]
    assert {{403, _, ""}, _jwt} = send_request.(Map.put(service, "aud", malformed), true, path)
    assert_receive {:cloudflare_denial, event}
    assert event.aud.array_count == 5
    assert event.aud.values == []
    assert event.aud.malformed_entries_truncated

    assert event.aud.malformed_entries == [
             %{type: :string, length_bytes: 19},
             %{type: :number},
             %{type: :boolean},
             %{type: :object}
           ]

    refute inspect(event) =~ "synthetic-"

    malformed_claims =
      service |> Map.merge(%{"aud" => true, "common_name" => nil}) |> Map.delete("sub")

    assert {{403, _, ""}, _jwt} = send_request.(malformed_claims, true, path)
    assert_receive {:cloudflare_denial, event}
    assert event.aud.shape == :boolean
    assert event.aud.array_count == nil
    assert event.aud.malformed_entries == [%{type: :boolean}]
    assert event.common_name == %{present: true, type: :null}
    assert event.sub == %{present: false, type: :missing, empty: nil}

    forged =
      Map.merge(service, %{
        "aud" => @service_audience,
        "iss" => "https://other.example.test",
        "exp" => now,
        "sub" => "synthetic-subject"
      })

    assert {{403, _, ""}, jwt} = send_request.(forged, false, path)
    assert_receive {:cloudflare_denial, event}
    assert event.reason == :jwt_issuer_invalid
    refute event.signature_verified
    refute event.claims_verified
    assert event.aud.values_redacted and event.aud.values == []
    assert event.aud.exact_grant_match
    assert event.sub == %{present: true, type: :string, empty: false}
    assert event.checks.issuer == :failed
    assert event.checks.timestamps == :failed
    assert event.checks.signing_key == :passed
    assert event.checks.signature == :failed
    assert event.checks.route_grant == :passed
    refute inspect(event) =~ jwt
    refute inspect(event) =~ @service_audience
    refute inspect(event) =~ "synthetic-subject"
    refute inspect(event) =~ "https://other.example.test"
  end

  test "an independent JWKS lookup cannot delay the Cloudflare denial response", %{
    origin: origin,
    key: key,
    jwks: jwks
  } do
    capture_denials()
    test = self()

    keys =
      listener(
        {fn conn, _ ->
           send(test, {:keys_requested, self()})

           receive do
             :return_keys -> Plug.Conn.send_resp(conn, 200, jwks)
           after
             2_000 -> Plug.Conn.send_resp(conn, 503, "")
           end
         end, []}
      )

    config = Application.fetch_env!(:mondek, :access)
    provider = %{config.provider | jwks_url: "http://127.0.0.1:#{keys}/keys"}
    Application.put_env(:mondek, :access, %{config | provider: provider})

    jwt = signed(key, "service-multi-aud")
    headers = ["Connection: close", "Cf-Access-Jwt-Assertion: #{jwt}"]
    socket = open(origin, "GET", "/api/v1/incidents/health", headers, "")
    {head, ""} = read_head(socket)
    assert status(head) == 403
    assert head =~ "content-length: 0"
    assert_receive {:keys_requested, worker}
    refute_receive {:cloudflare_denial, _}
    send(worker, :return_keys)

    assert_receive {:cloudflare_denial,
                    %{reason: :cloudflare_aud_invalid, signature_verified: true}}

    :gen_tcp.close(socket)
  end

  defp capture_denials do
    handler = :cloudflare_denial_test
    assert :ok = :logger.add_handler(handler, DenialLogHandler, %{config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
  end

  defp capture_denial_log(request) do
    response = request.()
    assert_receive {:cloudflare_denial, event}, 3_000
    {response, inspect(event)}
  end

  defp mcp(gateway, headers, method, params) do
    request = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    assert {200, _, response} = http(gateway, "POST", "/mcp", headers, request)
    assert %{"result" => result} = Jason.decode!(response)
    result
  end

  test "OIDC ingress verifies a dedicated ID token and reserves the browser session", %{
    origin: origin,
    keys: keys,
    key: key
  } do
    config = Application.fetch_env!(:mondek, :access)
    issuer = @issuer <> "/realm/"

    provider = %{
      name: "oidc",
      algorithm: "RS256",
      issuer: issuer,
      audience: "synthetic-client",
      jwks_url: "http://127.0.0.1:#{keys}/oidc/keys"
    }

    Application.put_env(:mondek, :access, %{
      config
      | mode: :oidc_gateway,
        provider: provider,
        tokens: Map.put(config.tokens, :operator, @hop)
    })

    now = System.system_time(:second)

    claims = %{
      "iss" => issuer,
      "aud" => "synthetic-client",
      "sub" => "synthetic-operator",
      "iat" => now - 60,
      "exp" => now + 60
    }

    header = %{"alg" => "RS256", "kid" => "synthetic-key", "typ" => "JWT"}
    hop = ["X-Mondek-Ingress: #{@hop}"]

    token_header = fn header, claims ->
      message = encode(header) <> "." <> encode(claims)
      signature = Base.url_encode64(:public_key.sign(message, :sha256, key), padding: false)
      ["X-Mondek-OIDC-ID-Token: #{message}.#{signature}"]
    end

    proof = token_header.(header, claims)
    assert {401, _, _} = http(origin, "GET", "/guide", proof ++ html())

    assert {401, _, _} =
             http(
               origin,
               "GET",
               "/guide",
               ["X-Forwarded-User: synthetic-operator"] ++ hop ++ html()
             )

    assert {403, _, _} = http(origin, "GET", "/guide", hop ++ proof ++ proof ++ html())
    assert {401, _, _} = http(origin, "GET", "/api/v1/snapshot", hop ++ proof)
    assert {200, _, _} = http(origin, "GET", "/guide", hop ++ proof ++ html())

    array_aud = Map.merge(claims, %{"aud" => ["synthetic-client"], "azp" => "synthetic-client"})

    assert {200, _, _} =
             http(
               origin,
               "GET",
               "/guide",
               hop ++ token_header.(Map.delete(header, "typ"), array_aud) ++ html()
             )

    for {claim, value} <- [
          {"iss", @issuer <> "/realm"},
          {"aud", "another-client"},
          {"aud", ["synthetic-client", "another-client"]},
          {"azp", "another-client"},
          {"azp", nil},
          {"exp", now},
          {"nbf", now + 30},
          {"iat", now + 30},
          {"sub", ""}
        ] do
      proof = token_header.(header, Map.put(claims, claim, value))
      assert {403, _, _} = http(origin, "GET", "/guide", hop ++ proof ++ html())
    end

    proof = token_header.(Map.put(header, "typ", "at+jwt"), claims)
    assert {403, _, _} = http(origin, "GET", "/guide", hop ++ proof ++ html())
    assert :error = Mondek.GatewayKeys.fetch(provider.jwks_url, "synthetic-key")

    token = Base.url_encode64(:crypto.hash(:sha256, "synthetic-gateway-reader"), padding: false)
    grants_path = Path.join(System.tmp_dir!(), "mondek-oidc-api-#{Ecto.UUID.generate()}.json")
    on_exit(fn -> File.rm(grants_path) end)
    grant = %{name: "gateway-reader", token: token, operations: ["listHealthIncidents"]}
    File.write!(grants_path, Jason.encode!([grant]))
    File.chmod!(grants_path, 0o600)
    grants = MondekWeb.MachineAPI.load!(grants_path)
    access = Application.fetch_env!(:mondek, :access)
    Application.put_env(:mondek, :access, %{access | tokens: Map.merge(access.tokens, grants)})
    machine = ["X-Mondek-Ingress: #{token}"]
    assert {200, _, _} = http(origin, "GET", "/api/v1/incidents/health", machine)
    assert {403, _, _} = http(origin, "GET", "/api/v1/snapshot", machine)
  end

  test "remote MCP checks a Pomerium assertion's algorithm, issuer, audience and expiry", %{
    origin: origin
  } do
    {<<4, x::binary-size(32), y::binary-size(32)>>, signing_key} =
      :crypto.generate_key(:ecdh, :secp256r1)

    jwks =
      Jason.encode!(%{
        keys: [
          %{
            kty: "EC",
            alg: "ES256",
            use: "sig",
            kid: "synthetic-key",
            crv: "P-256",
            x: Base.url_encode64(x, padding: false),
            y: Base.url_encode64(y, padding: false)
          }
        ]
      })

    port = listener({fn conn, _ -> Plug.Conn.send_resp(conn, 200, jwks) end, []})
    config = Application.fetch_env!(:mondek, :access)

    provider = %{
      name: "pomerium",
      algorithm: "ES256",
      issuer: "localhost",
      audience: "localhost",
      jwks_url: "http://127.0.0.1:#{port}/.well-known/pomerium/jwks.json"
    }

    token = Base.url_encode64(:crypto.hash(:sha256, "synthetic-remote-ingress"), padding: false)

    Application.put_env(:mondek, :access, %{
      config
      | mode: :pomerium,
        provider: provider,
        tokens: Map.put(config.tokens, :remote_mcp, token)
    })

    now = System.system_time(:second)

    claims = %{
      "iss" => "localhost",
      "aud" => "localhost",
      "sub" => "synthetic-oidc",
      "iat" => now - 60,
      "exp" => now + 60
    }

    assertion = fn claims, alg ->
      message = encode(%{"alg" => alg, "kid" => "synthetic-key"}) <> "." <> encode(claims)
      der = :crypto.sign(:ecdsa, :sha256, message, [signing_key, :secp256r1])
      {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)

      [
        "X-Mondek-Ingress: #{token}",
        "X-Pomerium-Jwt-Assertion: #{message}.#{Base.url_encode64(<<r::256, s::256>>, padding: false)}"
      ]
    end

    assert {415, _, _} = http(origin, "POST", "/mcp", assertion.(claims, "ES256"))
    assert {403, _, _} = http(origin, "GET", "/guide", assertion.(claims, "ES256") ++ html())
    assert {403, _, _} = http(origin, "POST", "/mcp", assertion.(claims, "RS256"))

    for {claim, value} <- [
          {"iss", "other.example.test"},
          {"aud", "other.example.test"},
          {"exp", now}
        ] do
      assert {403, _, _} =
               http(origin, "POST", "/mcp", assertion.(Map.put(claims, claim, value), "ES256"))
    end
  end

  test "signing keys reject non-200, partial, oversized and redirected responses", %{keys: keys} do
    for path <- ~w(oversized partial non-success redirect) do
      refute match?(
               {:ok, _},
               Mondek.GatewayKeys.fetch("http://127.0.0.1:#{keys}/#{path}", "synthetic-key")
             )
    end
  end

  defp alice_actor do
    digest = :crypto.hash(:sha256, [@issuer, <<0>>, "synthetic-alice"])
    "cloudflare:" <> Base.url_encode64(digest, padding: false)
  end

  defp alice, do: synthetic("alice")
  defp synthetic(identity), do: ["X-Synthetic-Identity: #{identity}"]
  defp html, do: ["Accept: text/html", "Sec-Fetch-Mode: navigate"]
  defp cookies(browser), do: ["Cookie: #{browser.cookie}"]

  defp sign_in(port, headers \\ ["X-Synthetic-Identity: alice"]) do
    assert {200, response, body} = http(port, "GET", "/guide", headers ++ html())

    assert [cookie | _] =
             Regex.run(
               ~r/^set-cookie: (_mondek=[^;\r\n]+);.*secure.*HttpOnly.*SameSite=Lax/im,
               response,
               capture: :all_but_first
             )

    assert [csrf] =
             Regex.run(~r/name="csrf-token" content="([^"]+)"/, body, capture: :all_but_first)

    [view] =
      body |> LazyHTML.from_document() |> LazyHTML.query("[data-phx-main]") |> Enum.to_list()

    %{
      cookie: cookie,
      csrf: csrf,
      view: attr(view, "id"),
      session: attr(view, "data-phx-session"),
      static: attr(view, "data-phx-static")
    }
  end

  defp attr(node, name) do
    [value] = LazyHTML.attribute(node, name)
    value
  end

  defp upgrade(port, browser, headers) do
    params = URI.encode_query(%{"_csrf_token" => browser.csrf, "vsn" => "2.0.0"})

    socket =
      open(
        port,
        "GET",
        "/live/websocket?" <> params,
        headers ++
          cookies(browser) ++
          [
            "Origin: #{@origin}",
            "Connection: Upgrade",
            "Upgrade: websocket",
            "Sec-WebSocket-Version: 13",
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
          ],
        ""
      )

    {head, _} = read_head(socket)
    status = status(head)
    if status != 101, do: :gen_tcp.close(socket)
    {status, socket}
  end

  defp join(socket, browser) do
    event =
      Jason.encode!([
        "1",
        "1",
        "lv:" <> browser.view,
        "phx_join",
        %{
          "url" => @origin <> "/guide",
          "params" => %{"_mounts" => 0},
          "session" => browser.session,
          "static" => browser.static
        }
      ])

    mask = <<5, 6, 7, 8>>

    payload =
      for <<byte <- event>>, reduce: {[], 0} do
        {bytes, index} -> {[bxor(byte, :binary.at(mask, rem(index, 4))) | bytes], index + 1}
      end

    {reversed, _} = payload

    :ok =
      :gen_tcp.send(socket, [<<0x81, 0xFE, byte_size(event)::16>>, mask, Enum.reverse(reversed)])

    receive_reply(socket)
  end

  defp receive_reply(socket) do
    {1, payload} = frame(socket, 2_000)

    case Jason.decode!(payload) do
      [_, _, _, "phx_reply", _] = reply -> reply
      _ -> receive_reply(socket)
    end
  end

  defp assert_closed(socket, timeout \\ 2_000) do
    case frame(socket, timeout) do
      {8, _} -> :gen_tcp.close(socket)
      {1, _} -> assert_closed(socket, timeout)
      {:error, :closed} -> :ok
    end
  end

  defp frame(socket, timeout) do
    with {:ok, <<_::4, opcode::4, 0::1, len::7>>} <- :gen_tcp.recv(socket, 2, timeout) do
      length =
        case len do
          126 ->
            {:ok, <<n::16>>} = :gen_tcp.recv(socket, 2, timeout)
            n

          127 ->
            {:ok, <<n::64>>} = :gen_tcp.recv(socket, 8, timeout)
            n

          n ->
            n
        end

      {:ok, payload} = if length == 0, do: {:ok, ""}, else: :gen_tcp.recv(socket, length, timeout)
      {opcode, payload}
    end
  end

  defp http(port, method, path, headers, body \\ "") do
    socket = open(port, method, path, ["Connection: close" | headers], body)
    {head, rest} = read_head(socket)
    {status(head), head, rest <> read_body(socket)}
  end

  defp open(port, method, path, headers, body) do
    {:ok, socket} = dial(port)
    headers = ["#{method} #{path} HTTP/1.1", "Host: localhost" | headers]

    headers =
      if body == "" and method != "POST",
        do: headers,
        else: headers ++ ["Content-Length: #{byte_size(body)}"]

    :ok = :gen_tcp.send(socket, [Enum.join(headers, "\r\n"), "\r\n\r\n", body])
    socket
  end

  defp status(<<"HTTP/1.1 ", status::binary-size(3), _::binary>>), do: String.to_integer(status)

  defp read_head(socket, data \\ "") do
    case :binary.split(data, "\r\n\r\n") do
      [head, rest] ->
        {head, rest}

      _ ->
        {:ok, bytes} = :gen_tcp.recv(socket, 0, 3_000)
        read_head(socket, data <> bytes)
    end
  end

  defp read_body(socket, data \\ []) do
    case :gen_tcp.recv(socket, 0, 3_000) do
      {:ok, bytes} -> read_body(socket, [bytes | data])
      {:error, :closed} -> data |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp dial(port), do: :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

  defp listener(plug) do
    port(start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false}))
  end

  defp port(pid) do
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp test_gateway(upstream, key) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, {_, port}} = :inet.sockname(listener)
    pid = spawn_link(fn -> accept(listener, upstream, key) end)

    on_exit(fn ->
      Process.unlink(pid)
      Process.exit(pid, :shutdown)
    end)

    port
  end

  defp accept(listener, upstream, key) do
    case :gen_tcp.accept(listener) do
      {:ok, downstream} ->
        worker =
          spawn_link(fn ->
            receive do
              :proxy -> proxy(downstream, upstream, key)
            end
          end)

        :ok = :gen_tcp.controlling_process(downstream, worker)
        send(worker, :proxy)
        accept(listener, upstream, key)

      {:error, :closed} ->
        :ok
    end
  end

  defp proxy(downstream, upstream, key) do
    {head, body} = read_head(downstream)
    [request | fields] = String.split(head, "\r\n")

    identity =
      Enum.find_value(fields, fn
        "X-Synthetic-Identity: " <> name -> name
        _ -> nil
      end)

    forwarded =
      Enum.reject(fields, fn line ->
        name = line |> String.split(":", parts: 2) |> hd() |> String.downcase()
        name in ["x-mondek-ingress", "cf-access-jwt-assertion", "x-synthetic-identity"]
      end)

    {:ok, socket} = dial(upstream)

    hops =
      case identity do
        "policy-agent" -> ["X-Mondek-Ingress: #{@policy_hop}"]
        "mcp-client" -> ["X-Mondek-Ingress: #{@mcp_hop}"]
        _ -> []
      end

    assertions =
      case identity do
        name when name in [nil, "policy-agent", "mcp-client"] ->
          []

        "repeated" ->
          List.duplicate("Cf-Access-Jwt-Assertion: #{signed(key, "alice")}", 2)

        name ->
          ["Cf-Access-Jwt-Assertion: #{signed(key, name)}"]
      end

    :ok =
      :gen_tcp.send(socket, [
        Enum.join([request | forwarded] ++ hops ++ assertions, "\r\n"),
        "\r\n\r\n",
        body
      ])

    :ok = :inet.setopts(socket, active: true)
    :ok = :inet.setopts(downstream, active: true)
    relay(socket, downstream)
  end

  defp relay(upstream, downstream) do
    receive do
      {:tcp, ^upstream, data} ->
        :gen_tcp.send(downstream, data)
        relay(upstream, downstream)

      {:tcp, ^downstream, data} ->
        :gen_tcp.send(upstream, data)
        relay(upstream, downstream)

      {:tcp_closed, _} ->
        :ok

      {:tcp_error, _, _} ->
        :ok
    after
      15_000 -> :ok
    end
  end

  defp signed(key, identity) do
    now = System.system_time(:second)
    subject = if identity == "bob", do: "synthetic-bob", else: "synthetic-alice"

    base = %{
      "iss" => @issuer,
      "aud" => [@audience],
      "type" => "app",
      "sub" => subject,
      "iat" => now,
      "exp" => now + 60
    }

    service =
      Map.merge(base, %{
        "aud" => [@service_audience],
        "sub" => "",
        "common_name" => @incident_client
      })

    claims =
      case identity do
        "alice-scalar" -> Map.put(base, "aud", @audience)
        "short" -> Map.put(base, "exp", now + 2)
        "expired" -> Map.merge(base, %{"iat" => now - 60, "exp" => now})
        "future" -> Map.put(base, "nbf", now + 60)
        "service" -> Map.put(base, "common_name", "synthetic-service")
        "incident-reader" -> service
        "result-reader" -> Map.put(service, "common_name", @result_client)
        "service-wrong-audience" -> Map.put(service, "aud", [@audience])
        "service-wrong-client" -> Map.put(service, "common_name", "unlisted.access")
        "service-wrong-issuer" -> Map.put(service, "iss", "https://unrelated.example.test")
        "service-wrong-type" -> Map.put(service, "type", "synthetic-non-app")
        "service-missing-aud" -> Map.delete(service, "aud")
        "service-empty-aud" -> Map.put(service, "aud", [])
        "service-empty-aud-string" -> Map.put(service, "aud", "")
        "service-number-aud" -> Map.put(service, "aud", [42])
        "service-missing-common-name" -> Map.delete(service, "common_name")
        "service-invalid-common-name" -> Map.put(service, "common_name", true)
        "service-unconfigured-audience" -> Map.put(service, "aud", [String.duplicate("c", 64)])
        "service-missing-exp" -> Map.delete(service, "exp")
        "service-unknown-key" -> service
        "service-wrong-algorithm" -> service
        "service-with-user" -> Map.put(service, "sub", subject)
        "service-missing-sub" -> Map.delete(service, "sub")
        "service-missing-sub-wrong-signature" -> Map.delete(service, "sub")
        "service-null-sub" -> Map.put(service, "sub", nil)
        "service-expired" -> Map.merge(service, %{"iat" => now - 60, "exp" => now})
        "service-multi-aud" -> Map.put(service, "aud", [@service_audience, @audience])
        "service-wrong-signature" -> service
        "user-machine-aud" -> Map.put(base, "aud", [@service_audience])
        "wrong-audience" -> Map.put(base, "aud", ["another-application"])
        _ -> base
      end

    algorithm = if identity == "service-wrong-algorithm", do: "RS512", else: "RS256"
    kid = if identity == "service-unknown-key", do: "synthetic-unknown-key", else: "synthetic-key"

    valid? =
      identity not in ~w(wrong-signature service-wrong-signature service-missing-sub-wrong-signature)

    sign_assertion(key, claims, algorithm, kid, valid?)
  end

  defp sign_assertion(key, claims, algorithm, kid, valid?) do
    header = encode(%{"alg" => algorithm, "kid" => kid})
    message = header <> "." <> encode(claims)
    signature = if valid?, do: :public_key.sign(message, :sha256, key), else: <<0>>
    message <> "." <> Base.url_encode64(signature, padding: false)
  end

  defp encode(data), do: data |> Jason.encode!() |> Base.url_encode64(padding: false)
end
