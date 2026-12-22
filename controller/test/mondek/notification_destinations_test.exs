# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDestinationsTest do
  use ExUnit.Case, async: true
  alias Mondek.NotificationDestinations

  @moduletag :tmp_dir

  @mail %{
    "id" => "email",
    "type" => "smtp",
    "label" => "Operations",
    "host" => "relay",
    "from" => "monitor@example.invalid",
    "to" => "ops@example.invalid"
  }
  @hook %{
    "id" => "previous-hook",
    "type" => "webhook",
    "label" => "Prior endpoint",
    "url" => "https://example.invalid/hooks",
    "headers" => %{"Authorization" => "private-value"}
  }
  @document %{"revision" => 1, "active" => ["email"], "destinations" => [@mail, @hook]}

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "notifications.json")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "")
    File.chmod!(path, 0o600)
    %{path: path}
  end

  defp load(path, data) do
    File.write!(path, Jason.encode!(data))
    NotificationDestinations.load!(path)
  end

  test "active mail and inactive webhooks retain their own transport settings", %{path: path} do
    config = load(path, @document)
    assert config.active == "email"
    assert config.revision == 1
    assert config.destinations["email"] == %{type: :smtp, label: "Operations", to: @mail["to"]}
    smtp = config.smtp[@mail["to"]]
    assert smtp[:destination_id] == "email"
    assert smtp[:transport] == :plain
    assert smtp[:port] == 25
    assert smtp[:timeout_ms] == 10_000
    assert config.webhook.active == nil
    assert config.webhook.destinations["previous-hook"].headers == @hook["headers"]

    secure =
      Map.merge(@mail, %{
        "port" => 465,
        "transport" => "tls",
        "username" => "ops",
        "password" => "private-value"
      })

    hook = Map.put(@hook, "template", "teams")

    selected =
      load(path, %{@document | "active" => [hook["id"]], "destinations" => [hook, secure]})

    assert selected.webhook.active == hook["id"]
    assert selected.webhook.destinations[hook["id"]].template
    assert selected.smtp[@mail["to"]][:password] == "private-value"
    assert selected.smtp[@mail["to"]][:port] == 465
    assert selected.smtp[@mail["to"]][:transport] == :tls
  end

  test "rejects ambiguous selections, endpoint aliases, unknown fields and invalid transports", %{
    path: path
  } do
    for changes <- [
          %{"revision" => 0},
          %{"revision" => 1.5},
          %{"revision" => 9_223_372_036_854_775_808},
          %{"active" => []},
          %{"active" => ["email", "previous-hook"]},
          %{"active" => ["unknown"]},
          %{"extra" => "private-value"},
          %{"destinations" => [@mail, %{@hook | "id" => "email"}]},
          %{"destinations" => [@mail, %{@mail | "id" => "relay2", "host" => "other"}]},
          %{
            "destinations" => [
              @mail,
              @hook,
              %{@hook | "id" => "copy", "url" => "https://EXAMPLE.INVALID:443/hooks"}
            ]
          },
          %{"destinations" => [@mail, %{@hook | "label" => "  "}]},
          %{"destinations" => [@mail, %{@hook | "id" => "space here"}]},
          %{
            "destinations" => [@mail, %{@hook | "url" => "http://example.invalid/private-value"}]
          },
          %{"destinations" => [@mail, %{@hook | "headers" => %{"Host" => "private-value"}}]},
          %{"destinations" => [@mail, Map.put(@hook, "template", "missing.json")]},
          %{"destinations" => [Map.put(@mail, "password", "private-value")]},
          %{"destinations" => [Map.put(@mail, "port", "private-value")]},
          %{"destinations" => [Map.put(@mail, "url", "private-value")]},
          %{"destinations" => [%{@mail | "type" => "private-value"}]}
        ] do
      error = assert_raise ArgumentError, fn -> load(path, Map.merge(@document, changes)) end
      refute Exception.message(error) =~ "private-value"
    end
  end

  test "all inactive entries count toward the sixteen endpoint bound", %{path: path} do
    others =
      for n <- 1..16, do: %{@mail | "id" => "drain-#{n}", "to" => "drain-#{n}@example.invalid"}

    assert load(path, %{@document | "destinations" => [@mail | tl(others)]}).active == "email"

    assert_raise ArgumentError, fn ->
      load(path, %{@document | "destinations" => [@mail | others]})
    end
  end

  test "rejects duplicate JSON fields and enforces the private file size and group", %{path: path} do
    File.write!(path, String.replace_prefix(Jason.encode!(@document), "{", ~s({"revision":2,)))
    assert_raise ArgumentError, fn -> NotificationDestinations.load!(path) end
    File.write!(path, Jason.encode!(@document))
    File.chmod!(path, 0o640)
    gid = File.stat!(path).gid
    assert_raise ArgumentError, fn -> NotificationDestinations.load!(path) end
    assert_raise ArgumentError, fn -> NotificationDestinations.load!(path, gid + 1) end
    assert NotificationDestinations.load!(path, gid).active == "email"
    File.chmod!(path, 0o644)
    assert_raise ArgumentError, fn -> NotificationDestinations.load!(path, gid) end
    File.chmod!(path, 0o600)
    File.write!(path, Jason.encode!(@document) <> String.duplicate(" ", 65_536))
    assert_raise ArgumentError, fn -> NotificationDestinations.load!(path) end
  end
end
