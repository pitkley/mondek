# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationFanout do
  @moduledoc false
  import ExUnit.Callbacks

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, _, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    send(owner, {:received, conn.request_path, id})
    Plug.Conn.send_resp(conn, if(conn.request_path == "/b", do: 503, else: 204), "")
  end

  def configure(dir, base \\ "https://example.invalid", ids \\ ~w(a b c)) do
    keys = [:notification_destinations, :webhook]
    original = Map.new(keys, &{&1, Application.fetch_env(:mondek, &1)})
    path = Path.join(dir, "receivers.json")

    on_exit(fn ->
      File.rm(path)

      for {key, value} <- original do
        case value do
          :error -> Application.delete_env(:mondek, key)
          {:ok, config} -> Application.put_env(:mondek, key, config)
        end
      end
    end)

    destinations =
      for id <- ids do
        %{type: "webhook", id: id, label: "Receiver #{id}", url: "#{base}/#{id}"}
      end

    File.write!(
      path,
      Jason.encode!(%{active: Enum.take(ids, 2), revision: 1, destinations: destinations})
    )

    File.chmod!(path, 0o600)
    config = Mondek.NotificationDestinations.load!(path, nil, :qualification)
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :webhook, config.webhook)
  end

  def select([first | _] = ids) do
    file = Application.fetch_env!(:mondek, :notification_destinations)

    Application.put_env(:mondek, :notification_destinations, %{
      file
      | active: first,
        active_ids: ids,
        revision: file.revision + 1
    })
  end
end
