# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.DestinationTestsTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Mondek.{NotificationTests, NotificationDestinations}

  @endpoint MondekWeb.Endpoint
  @moduletag :tmp_dir

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    audit = Repo.get!(NotificationTests, id)
    send(owner, {:test_request, conn.request_path, audit, Jason.decode!(body)})

    Plug.Conn.send_resp(
      conn,
      if(conn.request_path == "/a", do: 503, else: 204),
      "private-response"
    )
  end

  setup %{tmp_dir: dir} do
    Repo.delete_all(NotificationTests)
    keys = [:notification_adapter, :notification_destinations, :notification_generation]
    original = Map.new(keys, &{&1, Application.fetch_env(:mondek, &1)})
    path = Path.join(dir, "notifications.json")
    file_env = "MONDEK_NOTIFICATION_CONFIG_FILE"
    previous = System.get_env(file_env)

    on_exit(fn ->
      Repo.delete_all(NotificationTests)

      for {k, value} <- original do
        case value do
          {:ok, x} -> Application.put_env(:mondek, k, x)
          :error -> Application.delete_env(:mondek, k)
        end
      end

      if previous, do: System.put_env(file_env, previous), else: System.delete_env(file_env)
      File.rm(path)
    end)

    pid = start_supervised!({Bandit, plug: {__MODULE__, self()}, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    entries =
      for id <- ~w(a b) do
        %{
          "id" => id,
          "label" => "Receiver #{id}",
          "type" => "webhook",
          "url" => "http://127.0.0.1:#{port}/#{id}",
          "headers" => %{"Authorization" => "private-credential"}
        }
      end

    raw = %{"active" => ["a"], "revision" => 1, "destinations" => entries}
    File.write!(path, Jason.encode!(raw))
    File.chmod!(path, 0o600)
    System.put_env(file_env, path)
    config = NotificationDestinations.load!(path)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.put_env(:mondek, :notification_destinations, config)
    %{path: path, raw: raw, config: config}
  end

  test "validate without sending, then explicitly confirm only one inactive destination", %{
    path: path,
    raw: raw
  } do
    {:ok, view, html} = live(build_conn(), "/notifications")
    assert html =~ "Destination tests"
    refute html =~ "private-credential"
    refute html =~ "127.0.0.1:"
    view |> element("#validate-notification-config") |> render_click()
    assert render_async(view) =~ "matches the running configuration"
    File.write!(path, Jason.encode!(%{raw | "revision" => 2, "active" => ["a", "b"]}))
    assert {:ok, 2, false} = NotificationTests.validate_file()
    File.write!(path, "private-credential")
    assert {:error, :invalid} = NotificationTests.validate_file()
    render_click(view, "send_test", %{"id" => "a"})
    refute Repo.exists?(NotificationTests)
    view |> element("#notification-test-b") |> render_click()
    render_click(view, "send_test", %{"id" => "a"})
    refute Repo.exists?(NotificationTests)
    view |> element("#confirm-notification-test") |> render_click()
    html = render_async(view, 3000)
    assert html =~ "Receiver accepted the test"
    refute html =~ "private-response"

    assert_receive {:test_request, "/b",
                    %{id: id, actor: "Local operator", status: "unconfirmed"},
                    %{
                      "test" => true,
                      "notification" => %{"event" => "test", "title" => "Mondek test", "id" => id}
                    }}

    assert [%{id: ^id, status: "accepted"}] = NotificationTests.history()
    assert {:error, :limited} = NotificationTests.send_test("a", "Other operator")
    refute_received {:test_request, _, _, _}
    refute Repo.exists?(Occurrence)
    refute Repo.exists?(Attempt)
    refute Repo.exists?(Mondek.CorrelationCredit)
    assert [[0]] == Repo.query!("SELECT count(*) FROM notification_events").rows
  end

  test "paused, forged, and stale sends never reach the receiver" do
    assert {:error, :unknown} = NotificationTests.send_test("https://example.invalid", "Operator")
    {:ok, view, _} = live(build_conn(), "/notifications")
    view |> element("#notification-test-b") |> render_click()
    Application.put_env(:mondek, :notification_adapter, :off)
    view |> element("#confirm-notification-test") |> render_click()
    assert render_async(view) =~ "Delivery is paused. No test sent."
    view |> element("#validate-notification-config") |> render_click()
    assert render_async(view) =~ "matches the running configuration"
    assert {:error, :paused} = NotificationTests.send_test("b", "Operator")
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.put_env(:mondek, :notification_generation, {-1, nil})
    assert {:error, :stale_notification_config} = NotificationTests.send_test("b", "Operator")
    refute Repo.exists?(NotificationTests)
    refute_received {:test_request, _, _, _}
  end

  test "simultaneous operators cannot bypass the admission limit and retryable failures are not retried" do
    results =
      for id <- 1..5, do: Task.async(fn -> NotificationTests.send_test("a", "Operator #{id}") end)

    results = Task.await_many(results)
    assert Enum.count(results, &(&1 == {:error, :limited})) == 4
    assert {:ok, "rejected"} in results
    assert_receive {:test_request, "/a", _, _}
    refute_received {:test_request, _, _, _}
    assert Repo.aggregate(NotificationTests, :count) == 1
    Repo.update_all(NotificationTests, set: [inserted_at: DateTime.add(Monitoring.now(), -15)])
    assert {:error, :limited} = NotificationTests.send_test("a", "Operator")
    assert {:ok, "accepted"} = NotificationTests.send_test("b", "Operator")
  end

  test "templates that would hide the test marker cannot send", %{config: config} do
    file =
      put_in(config, [:webhook, :destinations, "a", :template], %{
        "Mondek test" => "normal incident"
      })

    Application.put_env(:mondek, :notification_destinations, file)
    assert {:ok, "unsafe_template"} = NotificationTests.send_test("a", "Operator")
    refute_received {:test_request, _, _, _}
  end

  test "the Teams template renders the synthetic test", %{config: config} do
    template = Mondek.NotificationTemplate.load!(Mondek.WebhookNotification.teams_path())
    file = put_in(config, [:webhook, :destinations, "b", :template], template)
    Application.put_env(:mondek, :notification_destinations, file)
    assert {:ok, "accepted"} = NotificationTests.send_test("b", "Operator")
    assert_receive {:test_request, "/b", _, %{"attachments" => [attachment]}}
    assert Jason.encode!(attachment) =~ "Mondek test"
  end
end
