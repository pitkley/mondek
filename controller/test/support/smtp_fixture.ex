# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.SMTPFixture do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks

  def config(port) do
    [
      host: "127.0.0.1",
      port: port,
      transport: :plain,
      from: "mondek@example.invalid",
      to: "operator@example.invalid",
      username: nil,
      password: nil,
      timeout_ms: 1000
    ]
  end

  def receiver(extra_env \\ []) do
    script = Path.expand("../../../tests/deployment/smtp_receiver.py", __DIR__)

    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 8192},
        {:args, [script]},
        {:env,
         Enum.map(
           [
             {"SMTP_PORT", "0"},
             {"HTTP_PORT", "0"},
             {"FIXTURE_BIND", "127.0.0.1"},
             {"FIXTURE_EXIT_ON_STDIN_EOF", "true"}
           ] ++ extra_env,
           fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end
         )}
      ])

    on_exit(fn ->
      if Port.info(port), do: Port.close(port)
    end)

    assert_receive {^port, {:data, {:eol, ready}}}, 5000
    ports = Jason.decode!(ready)
    %{port: port, url: "http://127.0.0.1:#{ports["http_port"]}", smtp_port: ports["smtp_port"]}
  end

  def request(receiver, path, body \\ nil) do
    url = String.to_charlist(receiver.url <> path)

    result =
      if body,
        do:
          :httpc.request(:post, {url, [], ~c"application/json", Jason.encode!(body)}, [],
            body_format: :binary
          ),
        else: :httpc.request(:get, {url, []}, [], body_format: :binary)

    assert {:ok, {{_, 200, _}, _, response}} = result
    Jason.decode!(response)
  end
end
