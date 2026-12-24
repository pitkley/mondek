# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RuntimeConfigurationTest do
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @variables ~w(MONDEK_TEST_DATABASE MONDEK_RETENTION_RECEIPT_DAYS MONDEK_RETENTION_HISTORY_DAYS MONDEK_RETENTION_MAX_OBSERVATIONS MONDEK_DEPLOYMENT_MODE SECRET_KEY_BASE DATABASE_URL MONDEK_DATABASE_POOL_SIZE PGSSLMODE PGSSLROOTCERT PGPASSWORD PGHOST PGPORT PGUSER PGDATABASE PORT MONDEK_PUBLIC_URL MONDEK_SEED_DEMO MONDEK_NOTIFICATION_ADAPTER MONDEK_NOTIFICATION_CONFIG_FILE MONDEK_NOTIFICATION_CONFIG_GROUP_ID MONDEK_WEBHOOK_URL MONDEK_WEBHOOK_CONFIG_FILE MONDEK_WEBHOOK_CONFIG_GROUP_ID MONDEK_CONFIGURATION_GIT_HEADER_AUTH MONDEK_CONFIGURATION_GIT_TOKEN MONDEK_CONFIGURATION_GIT_TOKEN_FILE MONDEK_SMTP_HOST MONDEK_SMTP_PORT MONDEK_SMTP_TRANSPORT MONDEK_SMTP_USERNAME MONDEK_SMTP_PASSWORD MONDEK_SMTP_FROM MONDEK_SMTP_TO MONDEK_SMTP_TIMEOUT_MS)

  setup do
    variables =
      @variables ++ Enum.map(@variables, &String.replace_prefix(&1, "MONDEK_", "WATCHPOST_"))

    original = Map.new(variables, &{&1, System.get_env(&1)})
    Enum.each(variables, &System.delete_env/1)
    System.put_env("PGDATABASE", "runtime_test")

    on_exit(fn ->
      Enum.each(original, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  defp configuration do
    @runtime |> Config.Reader.read!(env: :prod) |> Keyword.fetch!(:mondek)
  end

  test "Git file mode starts without reading the file or accepting the environment token" do
    assert configuration()[:configuration_git_token_file] == nil
    assert configuration()[:configuration_git_token] == nil

    System.put_env("MONDEK_CONFIGURATION_GIT_TOKEN", "short")

    assert_raise RuntimeError,
                 ~r/MONDEK_CONFIGURATION_GIT_TOKEN must contain at least 32 bytes/,
                 &configuration/0

    for path <- ["/nonexistent/private/mondek-token", ""] do
      System.put_env("MONDEK_CONFIGURATION_GIT_TOKEN_FILE", path)
      assert configuration()[:configuration_git_token_file] == path
      assert configuration()[:configuration_git_token] == nil
    end
  end

  test "configuration Git header authentication requires explicit opt-in" do
    assert configuration()[:configuration_git_header_auth] == false

    for {setting, expected} <- [{"true", true}, {"false", false}] do
      System.put_env("MONDEK_CONFIGURATION_GIT_HEADER_AUTH", setting)
      assert configuration()[:configuration_git_header_auth] == expected
    end

    for setting <- ["", "yes", "1"] do
      System.put_env("MONDEK_CONFIGURATION_GIT_HEADER_AUTH", setting)

      assert_raise RuntimeError,
                   "MONDEK_CONFIGURATION_GIT_HEADER_AUTH must be true or false",
                   &configuration/0
    end
  end

  test "development and test database defaults remain isolated from production" do
    System.delete_env("PGDATABASE")
    System.delete_env("MONDEK_TEST_DATABASE")

    for {environment, database} <- [dev: "mondek_dev", test: "mondek_test"] do
      repo = Config.Reader.read!(@runtime, env: environment)[:mondek][Mondek.Repo]
      assert repo[:database] == database
      assert repo[:port] == 55432
    end

    System.put_env("PGDATABASE", "production_database")
    System.put_env("MONDEK_TEST_DATABASE", "isolated_test")
    repo = Config.Reader.read!(@runtime, env: :test)[:mondek][Mondek.Repo]
    assert repo[:database] == "isolated_test"
  end

  test "production refuses missing and empty database names or empty URLs" do
    for value <- [nil, ""], url <- [nil, ""] do
      if value, do: System.put_env("PGDATABASE", value), else: System.delete_env("PGDATABASE")
      if url, do: System.put_env("DATABASE_URL", url), else: System.delete_env("DATABASE_URL")

      assert_raise RuntimeError,
                   "PGDATABASE is required in production when DATABASE_URL is not set",
                   &configuration/0
    end
  end

  test "production accepts a database URL without PGDATABASE and preserves explicit ports" do
    System.delete_env("PGDATABASE")
    System.put_env("DATABASE_URL", "postgres://localhost/url_database")
    repo = configuration()[Mondek.Repo]
    assert repo[:database] == nil
    effective = Keyword.merge(repo, Ecto.Repo.Supervisor.parse_url(repo[:url]))
    assert effective[:database] == "url_database"
    assert effective[:port] == 5432
    System.delete_env("DATABASE_URL")
    System.put_env("PGDATABASE", "explicit_database")
    System.put_env("PGPORT", "6543")
    assert configuration()[Mondek.Repo][:database] == "explicit_database"
    assert configuration()[Mondek.Repo][:port] == 6543
  end

  test "deployment mode also avoids development database defaults in a dev build" do
    deployment()
    System.delete_env("PGDATABASE")

    assert_raise RuntimeError,
                 "PGDATABASE is required in production when DATABASE_URL is not set",
                 fn ->
                   Config.Reader.read!(@runtime, env: :dev)
                 end

    System.put_env("PGDATABASE", "deployment_database")
    repo = Config.Reader.read!(@runtime, env: :dev)[:mondek][Mondek.Repo]
    assert repo[:database] == "deployment_database"
    assert repo[:port] == 5432
  end

  test "database pool size retains its default and accepts positive sizes in every environment" do
    assert configuration()[Mondek.Repo][:pool_size] == 12

    for size <- [1, 4, 24], environment <- [:dev, :test, :prod] do
      System.put_env("MONDEK_DATABASE_POOL_SIZE", to_string(size))
      config = Config.Reader.read!(@runtime, env: environment)
      assert config[:mondek][Mondek.Repo][:pool_size] == size
    end

    deployment()
    assert configuration()[Mondek.Repo][:pool_size] == 24
  end

  test "invalid database pool sizes fail without exposing supplied values" do
    for value <- ["", "0", "-1", "1.5", "12connections", " 12", "private-invalid-value"] do
      System.put_env("MONDEK_DATABASE_POOL_SIZE", value)

      assert_raise RuntimeError,
                   "MONDEK_DATABASE_POOL_SIZE must be a positive integer",
                   &configuration/0
    end
  end

  test "development DATABASE_URL retains Ecto pool size precedence" do
    System.put_env("MONDEK_DATABASE_POOL_SIZE", "4")
    System.put_env("DATABASE_URL", "postgres://localhost/mondek_dev?pool_size=6")
    config = configuration()[Mondek.Repo]
    effective = Keyword.merge(config, Ecto.Repo.Supervisor.parse_url(config[:url]))
    assert effective[:pool_size] == 6
  end

  test "retention settings validate at startup and preserve defaults" do
    assert configuration()[:retention] == %{
             receipt_days: 7,
             history_days: 30,
             max_observations: 100_000
           }

    System.put_env("MONDEK_RETENTION_RECEIPT_DAYS", "14")
    System.put_env("MONDEK_RETENTION_HISTORY_DAYS", "60")
    System.put_env("MONDEK_RETENTION_MAX_OBSERVATIONS", "2000")

    assert configuration()[:retention] == %{
             receipt_days: 14,
             history_days: 60,
             max_observations: 2000
           }

    for name <-
          ~w(MONDEK_RETENTION_RECEIPT_DAYS MONDEK_RETENTION_HISTORY_DAYS MONDEK_RETENTION_MAX_OBSERVATIONS),
        value <- ["", "0", "-1", "1junk", "9999999999999"] do
      System.put_env(name, value)
      assert_raise RuntimeError, ~r/#{name} must be an integer/, &configuration/0
      System.put_env(name, "1")
    end
  end

  defp deployment do
    System.put_env(%{
      "MONDEK_DEPLOYMENT_MODE" => "true",
      "SECRET_KEY_BASE" => String.duplicate("test-only-secret-", 6),
      "PGPASSWORD" => "test-only-database-password",
      "MONDEK_PUBLIC_URL" => "https://monitoring.example.test",
      "MONDEK_NOTIFICATION_ADAPTER" => "smtp",
      "MONDEK_SMTP_HOST" => "relay",
      "MONDEK_SMTP_FROM" => "mondek@example.invalid",
      "MONDEK_SMTP_TO" => "operator@example.invalid"
    })
  end

  test "old setting names are ignored and current names remain authoritative" do
    System.put_env("WATCHPOST_SEED_DEMO", "false")
    assert configuration()[:seed_demo] == nil
    System.put_env("MONDEK_SEED_DEMO", "false")
    assert configuration()[:seed_demo] == nil
    System.put_env("WATCHPOST_DEPLOYMENT_MODE", "true")
    assert configuration()[:deployment_mode] == false
  end

  test "production outside deployment uses explicit database configuration with local endpoint settings" do
    config = configuration()
    assert config[:deployment_mode] == false
    assert config[:seed_demo] == nil
    assert config[MondekWeb.Endpoint][:check_origin] == false
    assert config[Mondek.Repo][:database] == "runtime_test"
    assert config[Mondek.Repo][:port] == 5432
    assert config[Mondek.Repo][:password] == nil
  end

  test "deployment installs the exact public origin and starts without controller-seeded checks" do
    deployment()
    System.put_env("MONDEK_SEED_DEMO", "true")
    config = configuration()

    assert config[:deployment_mode] == true
    assert config[:seed_demo] == nil
    assert config[:public_url] == "https://monitoring.example.test"

    assert config[MondekWeb.Endpoint][:url] == [
             scheme: "https",
             host: "monitoring.example.test",
             port: 443
           ]

    assert config[MondekWeb.Endpoint][:check_origin] == ["https://monitoring.example.test"]
  end

  test "missing deployment values fail by variable name without printing provided values" do
    for name <- ~w(SECRET_KEY_BASE PGPASSWORD MONDEK_PUBLIC_URL) do
      deployment()
      System.delete_env(name)
      assert_raise RuntimeError, "#{name} is required in deployment mode", &configuration/0
      System.put_env(name, "")
      assert_raise RuntimeError, "#{name} is required in deployment mode", &configuration/0
    end
  end

  test "deployment refuses short and known development session secrets" do
    deployment()

    for value <- ["short-private-value", String.duplicate("local-development-only-", 4)] do
      System.put_env("SECRET_KEY_BASE", value)

      assert_raise RuntimeError,
                   "SECRET_KEY_BASE must contain at least 64 bytes and must not use the development value",
                   &configuration/0
    end
  end

  test "database passwords retain literal special characters without URL encoding" do
    deployment()
    password = ~s(test-only-$dollar#hash@slash/quote"single'and space)
    System.put_env("PGPASSWORD", password)
    assert configuration()[Mondek.Repo][:password] == password
  end

  test "deployment rejects conflicting DATABASE_URL without exposing its contents" do
    deployment()
    System.put_env("DATABASE_URL", "postgres://private-user:private-password@db/db")

    assert_raise RuntimeError,
                 "Deployment mode uses PGHOST, PGPORT, PGUSER, PGDATABASE and PGPASSWORD; remove DATABASE_URL",
                 &configuration/0
  end

  test "database TLS is opt-in and supports required encryption and verified modes" do
    refute Keyword.has_key?(configuration()[Mondek.Repo], :ssl)
    deployment()
    System.put_env("PGSSLMODE", "disable")
    assert configuration()[Mondek.Repo][:ssl] == false
    System.put_env("PGSSLMODE", "require")
    assert configuration()[Mondek.Repo][:ssl] == [verify: :verify_none]
    System.put_env("PGSSLROOTCERT", "/run/certs/database-ca.pem")

    for mode <- ["verify-ca", "verify-full"] do
      System.put_env("PGSSLMODE", mode)
      ssl = configuration()[Mondek.Repo][:ssl]
      assert ssl[:verify] == :verify_peer
      assert ssl[:cacertfile] == "/run/certs/database-ca.pem"
      assert ssl[:server_name_indication] == :disable == (mode == "verify-ca")
    end
  end

  test "invalid or conflicting database TLS settings fail without exposing values" do
    for value <- ["", "prefer", "allow", "private-invalid-value"] do
      System.put_env("PGSSLMODE", value)

      assert_raise RuntimeError,
                   "PGSSLMODE must be disable, require, verify-ca or verify-full",
                   &configuration/0
    end

    System.delete_env("PGSSLMODE")
    System.put_env("PGSSLROOTCERT", "/private/ca.pem")

    assert_raise RuntimeError,
                 "PGSSLROOTCERT requires PGSSLMODE=verify-ca or verify-full",
                 &configuration/0

    System.delete_env("PGSSLROOTCERT")
    System.put_env("PGSSLMODE", "require")

    for query <- ["ssl=true", "ssl=false"] do
      System.put_env("DATABASE_URL", "postgres://private:secret@localhost/db?" <> query)

      assert_raise RuntimeError,
                   "Configure database TLS through PGSSLMODE or DATABASE_URL, not both",
                   &configuration/0
    end
  end

  test "development DATABASE_URL keeps Ecto ssl=true support" do
    url = "postgres://localhost/mondek_dev?ssl=true"
    System.put_env("DATABASE_URL", url)
    assert configuration()[Mondek.Repo][:url] == url
    refute Keyword.has_key?(configuration()[Mondek.Repo], :ssl)
    assert Ecto.Repo.Supervisor.parse_url(url)[:ssl] == true
    System.put_env("DATABASE_URL", "postgres://localhost/mondek_dev?sslmode=require")

    assert_raise RuntimeError,
                 "DATABASE_URL sslmode is unsupported; use PGSSLMODE or ssl=true",
                 &configuration/0

    System.put_env("DATABASE_URL", "postgres://localhost/mondek_dev")
    System.put_env("PGSSLMODE", "require")
    assert configuration()[Mondek.Repo][:ssl] == [verify: :verify_none]
  end

  test "public origin rejects insecure URLs and URL credentials or extra components" do
    deployment()

    for url <- [
          "http://monitoring.example.test",
          "https://user:secret@monitoring.example.test",
          "https://monitoring.example.test/prefix",
          "https://monitoring.example.test?secret=value",
          "https://monitoring.example.test#fragment",
          "https://monitoring.example.test:99999",
          "https://*.example.test",
          "https://"
        ] do
      System.put_env("MONDEK_PUBLIC_URL", url)

      assert_raise RuntimeError,
                   ~r/MONDEK_PUBLIC_URL must be an HTTPS origin/,
                   &configuration/0
    end
  end

  test "root slash is normalized and explicit HTTPS development ports are retained" do
    deployment()
    System.put_env("MONDEK_PUBLIC_URL", "https://localhost:4443/")
    config = configuration()
    assert config[:public_url] == "https://localhost:4443"
    assert config[MondekWeb.Endpoint][:check_origin] == ["https://localhost:4443"]
    assert config[MondekWeb.Endpoint][:url][:port] == 4443
  end

  test "invalid deployment toggle cannot silently select development defaults" do
    System.put_env("MONDEK_DEPLOYMENT_MODE", "yes")
    assert_raise RuntimeError, "MONDEK_DEPLOYMENT_MODE must be true or false", &configuration/0
  end

  @tag capture_log: true
  test "Phoenix accepts only the configured deployment WebSocket origin" do
    deployment()
    origins = configuration()[MondekWeb.Endpoint][:check_origin]

    for origin <- [
          "https://monitoring.example.test",
          "http://monitoring.example.test",
          "https://monitoring.example.test:4443",
          "https://other.example.test"
        ] do
      conn =
        Plug.Test.conn(:get, "http://controller:4000/live/websocket")
        |> Plug.Conn.put_req_header("origin", origin)
        |> Phoenix.Socket.Transport.check_origin(
          __MODULE__,
          MondekWeb.Endpoint,
          check_origin: origins
        )

      if origin == "https://monitoring.example.test" do
        refute conn.halted
      else
        assert conn.halted
        assert conn.status == 403
      end
    end
  end

  defp smtp do
    System.put_env(%{
      "MONDEK_SMTP_HOST" => "relay",
      "MONDEK_SMTP_FROM" => "mondek@example.invalid",
      "MONDEK_SMTP_TO" => "operator@example.invalid"
    })
  end

  @tag :tmp_dir
  test "the private file selects the adapter and pausing keeps restored definitions", %{
    tmp_dir: dir
  } do
    deployment()
    System.delete_env("MONDEK_NOTIFICATION_ADAPTER")
    Enum.each(~w(MONDEK_SMTP_HOST MONDEK_SMTP_FROM MONDEK_SMTP_TO), &System.put_env(&1, ""))
    path = Path.join(dir, "notifications.json")
    on_exit(fn -> File.rm(path) end)
    System.put_env("MONDEK_NOTIFICATION_CONFIG_FILE", path)

    mail = %{
      type: "smtp",
      id: "mail",
      label: "Mail",
      host: "relay",
      from: "a@example.invalid",
      to: "b@example.invalid"
    }

    hook = %{type: "webhook", id: "hook", label: "Hook", url: "https://example.invalid/hook"}
    file = %{revision: 1, active: ["hook"], destinations: [hook, mail]}
    File.write!(path, Jason.encode!(file))
    File.chmod!(path, 0o640)
    assert_raise ArgumentError, &configuration/0
    System.put_env("MONDEK_NOTIFICATION_CONFIG_GROUP_ID", to_string(File.stat!(path).gid))
    selected = configuration()
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "file")
    assert configuration() == selected
    assert selected[:notification_adapter] == :webhook
    assert selected[:webhook].active == "hook"
    refute selected[:smtp]
    refute selected[:webhook_url]
    assert selected[:notification_destinations].smtp[mail.to][:destination_id] == "mail"

    File.write!(path, Jason.encode!(%{file | revision: 2, active: ["mail"]}))
    enabled = configuration()
    assert enabled[:notification_adapter] == :smtp
    assert enabled[:smtp][:destination_id] == "mail"
    assert enabled[:webhook].destinations["hook"].url == hook.url
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "off")
    paused = configuration()
    assert paused[:notification_adapter] == :off
    assert paused[:notification_destinations] == enabled[:notification_destinations]
    assert paused[:smtp] == enabled[:smtp]
    assert paused[:webhook] == enabled[:webhook]
  end

  @tag :tmp_dir
  test "an invalid file fails closed, including when paused", %{tmp_dir: dir} do
    path = Path.join(dir, "private-value.json")
    on_exit(fn -> File.rm(path) end)
    System.put_env("MONDEK_NOTIFICATION_CONFIG_FILE", path)
    assert_raise ArgumentError, &configuration/0
    File.write!(path, "{private-value")
    File.chmod!(path, 0o600)
    assert_raise ArgumentError, &configuration/0

    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "off")

    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        paused = configuration()
        assert paused[:notification_adapter] == :off
        assert paused[:notification_destinations] == :invalid
        refute paused[:webhook]
        refute paused[:smtp]
        refute paused[:webhook_url]
      end)

    assert warning =~ "Invalid notification configuration"
    refute warning =~ "private-value"
  end

  test "explicit transport settings conflict with file mode" do
    System.put_env("MONDEK_NOTIFICATION_CONFIG_FILE", "private-value")

    for {name, value} <- [
          {"MONDEK_NOTIFICATION_ADAPTER", "smtp"},
          {"MONDEK_NOTIFICATION_ADAPTER", "webhook"},
          {"MONDEK_SMTP_HOST", "relay"},
          {"MONDEK_WEBHOOK_CONFIG_FILE", "private-value"},
          {"MONDEK_WEBHOOK_URL", "private-value"}
        ] do
      System.put_env(name, value)
      assert_raise ArgumentError, ~r/requires removing legacy/, &configuration/0
      System.delete_env(name)
    end

    System.put_env("MONDEK_NOTIFICATION_CONFIG_GROUP_ID", "-1")
    assert_raise ArgumentError, ~r/MONDEK_NOTIFICATION_CONFIG_GROUP_ID/, &configuration/0
  end

  test "deployment requires SMTP settings by default while local delivery stays webhook" do
    assert configuration()[:notification_adapter] == :webhook
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "")
    assert_raise RuntimeError, ~r/MONDEK_NOTIFICATION_ADAPTER/, &configuration/0
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "file")
    assert_raise RuntimeError, ~r/MONDEK_NOTIFICATION_CONFIG_FILE/, &configuration/0
    System.delete_env("MONDEK_NOTIFICATION_ADAPTER")
    deployment()
    Enum.each(~w(MONDEK_SMTP_HOST MONDEK_SMTP_FROM MONDEK_SMTP_TO), &System.delete_env/1)

    assert_raise ArgumentError, ~r/Invalid SMTP configuration/, &configuration/0
    smtp()
    config = configuration()
    assert config[:notification_adapter] == :smtp
    assert config[:smtp][:transport] == :plain
    assert config[:smtp][:port] == 25
    assert config[:smtp][:timeout_ms] == 10_000
  end

  test "delivery off accepts a deployment without transport settings or readable secrets" do
    deployment()
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "off")
    Enum.each(~w(MONDEK_SMTP_HOST MONDEK_SMTP_FROM MONDEK_SMTP_TO), &System.delete_env/1)
    assert configuration()[:notification_adapter] == :off

    System.put_env("MONDEK_WEBHOOK_CONFIG_FILE", "/nonexistent/unused-webhook-secret")
    System.put_env("MONDEK_WEBHOOK_CONFIG_GROUP_ID", "unused")
    System.put_env("MONDEK_SMTP_HOST", "unused")
    System.put_env("MONDEK_SMTP_TRANSPORT", "invalid")
    config = configuration()
    assert config[:notification_adapter] == :off
    refute Keyword.has_key?(config, :smtp)
    refute Keyword.has_key?(config, :webhook)
  end

  test "inactive transports stay configured so their frozen queues can drain" do
    path =
      Path.join(
        System.tmp_dir!(),
        "mondek-runtime-webhook-#{System.unique_integer([:positive])}.json"
      )

    File.write!(
      path,
      Jason.encode!(%{
        "active" => "ops",
        "destinations" => %{
          "ops" => %{"url" => "https://receiver.example.invalid/secret", "template" => "teams"}
        }
      })
    )

    File.chmod!(path, 0o600)
    on_exit(fn -> File.rm(path) end)
    deployment()
    System.put_env("MONDEK_WEBHOOK_CONFIG_FILE", path)
    config = configuration()
    assert config[:notification_adapter] == :smtp
    assert config[:webhook].active == "ops"
    assert config[:smtp][:host] == "relay"
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "webhook")
    config = configuration()
    assert config[:notification_adapter] == :webhook
    assert config[:smtp][:host] == "relay"
    assert config[:webhook].active == "ops"

    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "off")
    paused = configuration()
    assert paused[:notification_adapter] == :off
    assert paused[:webhook] == config[:webhook]
    assert paused[:smtp] == config[:smtp]
    System.put_env("MONDEK_WEBHOOK_CONFIG_FILE", "/nonexistent/unused-webhook-secret")
    assert configuration()[:smtp] == config[:smtp]
    refute configuration()[:webhook]

    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "webhook")
    System.delete_env("MONDEK_WEBHOOK_CONFIG_FILE")

    assert_raise RuntimeError,
                 "MONDEK_WEBHOOK_CONFIG_FILE is required for deployment webhooks",
                 &configuration/0
  end

  test "projected webhook Secret requires the configured group and safe permissions" do
    root = Path.join(System.tmp_dir!(), "mondek-runtime-projection-#{Ecto.UUID.generate()}")
    version = Path.join(root, "..2026_11_21")
    File.mkdir_p!(version)
    on_exit(fn -> File.rm_rf!(root) end)
    File.ln_s!("..2026_11_21", Path.join(root, "..data"))
    path = Path.join(root, "webhooks.json")
    File.ln_s!("..data/webhooks.json", path)
    target = Path.join(version, "webhooks.json")

    File.write!(
      target,
      Jason.encode!(%{
        "active" => "ops",
        "destinations" => %{"ops" => %{"url" => "https://receiver.example.invalid"}}
      })
    )

    deployment()
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "webhook")
    System.put_env("MONDEK_WEBHOOK_CONFIG_FILE", path)
    %{gid: group_id} = File.stat!(target)
    other_group = if group_id == 0, do: 1, else: 0
    invalid_file = ~r/^Invalid webhook configuration/

    File.chmod!(target, 0o600)
    assert configuration()[:webhook].active == "ops"

    File.chmod!(target, 0o440)
    assert_raise ArgumentError, invalid_file, &configuration/0

    System.put_env("MONDEK_WEBHOOK_CONFIG_GROUP_ID", Integer.to_string(other_group))
    assert_raise ArgumentError, invalid_file, &configuration/0

    for invalid <- ["", "-1", "4294967295", "sensitive-text"] do
      System.put_env("MONDEK_WEBHOOK_CONFIG_GROUP_ID", invalid)

      assert_raise RuntimeError,
                   "MONDEK_WEBHOOK_CONFIG_GROUP_ID must be an integer from 0 to 4294967294",
                   &configuration/0
    end

    System.put_env("MONDEK_WEBHOOK_CONFIG_GROUP_ID", Integer.to_string(group_id))
    assert configuration()[:webhook].active == "ops"

    for mode <- [0o460, 0o450, 0o444, 0o442, 0o441] do
      File.chmod!(target, mode)
      assert_raise ArgumentError, invalid_file, &configuration/0
    end

    File.chmod!(target, 0o640)
    assert configuration()[:webhook].active == "ops"

    File.write!(target, File.read!(target) <> String.duplicate(" ", 65_536))
    assert_raise ArgumentError, invalid_file, &configuration/0

    File.rm!(target)
    File.mkdir!(target)
    assert_raise ArgumentError, invalid_file, &configuration/0
  end

  test "SMTP credentials retain literal characters and require encrypted transport" do
    deployment()
    smtp()
    password = ~s(test-only-$dollar#hash@slash/quote"single'and space)

    System.put_env(%{
      "MONDEK_NOTIFICATION_ADAPTER" => "smtp",
      "MONDEK_SMTP_USERNAME" => "operator",
      "MONDEK_SMTP_PASSWORD" => password
    })

    assert_raise ArgumentError, ~r/Invalid SMTP configuration/, &configuration/0
    System.put_env("MONDEK_SMTP_TRANSPORT", "starttls")
    assert configuration()[:smtp][:password] == password
  end

  test "invalid SMTP options are rejected without printing supplied settings" do
    deployment()
    smtp()
    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "smtp")

    for {name, value, message} <- [
          {"MONDEK_SMTP_TRANSPORT", "private-value",
           "MONDEK_SMTP_TRANSPORT must be plain, starttls or tls"},
          {"MONDEK_SMTP_PORT", "private-value", "MONDEK_SMTP_PORT must be an integer"},
          {"MONDEK_SMTP_TIMEOUT_MS", "private-value", "MONDEK_SMTP_TIMEOUT_MS must be an integer"}
        ] do
      System.put_env(name, value)
      assert_raise RuntimeError, message, &configuration/0
      System.delete_env(name)
    end

    System.put_env("MONDEK_NOTIFICATION_ADAPTER", "private-value")

    assert_raise RuntimeError,
                 "MONDEK_NOTIFICATION_ADAPTER must be smtp, webhook or off",
                 &configuration/0
  end
end
