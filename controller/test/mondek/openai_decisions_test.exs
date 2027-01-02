# Copyright 2027 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OpenAIDecisionsTest do
  use ExUnit.Case, async: true
  alias Mondek.{OpenAIDecisions, NotificationProvider, NotificationProviderFacts}
  @now ~U[2026-12-14 10:00:00Z]
  @action %{type: "choice", name: "action", choice: "option_1"}
  @reason %{type: "choice", name: "reason", choice: "redundancy_available"}

  defp body(reasons) do
    Jason.encode!(%{
      request_id: "private-id",
      facts: %{health: "CRIT"},
      reason_codes: reasons,
      outcomes: [
        %{handle: "private-page", send: ["page_owner"], omit: []},
        %{
          handle: "private-email",
          send: ["email_backup"],
          omit: [%{action: "page_owner", until: "replaced"}]
        }
      ]
    })
  end

  defp response(answers), do: Jason.encode!(%{model: "gpt-6-luna", answers: answers})

  test "only approved facts and role descriptions leave, with local reply binding and strict deadline" do
    reasons = ~w(urgent redundancy_available)
    {payload, binding} = OpenAIDecisions.prepare(body(reasons), "Policy")
    refute payload =~ "private"

    assert %{"input" => input, "questions" => [action, reason]} =
             Jason.decode!(payload)

    assert Jason.decode!(input) == %{
             "facts" => %{"health" => "CRIT"},
             "default_send" => ["page_owner"]
           }

    assert Enum.map(action["choices"], & &1["description"]) == [
             "send page_owner",
             "send email_backup, replace page_owner",
             "Insufficient evidence or no authorized option fits."
           ]

    assert Enum.map(reason["choices"], & &1["value"]) == reasons
    assert {:ok, bytes} = OpenAIDecisions.translate(response([@action, @reason]), binding)
    deadline = DateTime.add(@now, 5)

    local = %{
      id: "private-id",
      choices: %{"private-email" => {"email", []}},
      reasons: reasons,
      deadline: deadline,
      key: :k
    }

    assert {:ok, %{k: "email"}, "redundancy_available", []} =
             NotificationProvider.reply(local, bytes, DateTime.add(@now, 4))

    assert {:fallback, :invalid_reply} = NotificationProvider.reply(local, bytes, deadline)

    for bad <- [
          [],
          [@action],
          [@action, @action],
          [@action, @reason, @reason],
          [%{@action | type: "refusal"}, @reason],
          [%{@action | choice: "unknown"}, @reason],
          [@action, %{@reason | choice: "private"}]
        ] do
      assert :error = OpenAIDecisions.translate(response(bad), binding)
    end

    duplicate =
      String.replace(response([@action, @reason]), "{", ~s({"answers":[],), global: false)

    assert :error = OpenAIDecisions.translate(duplicate, binding)
  end

  test "single reason and explicit abstention" do
    {_, binding} = OpenAIDecisions.prepare(body(["urgent"]), "Policy")

    assert {:ok, bytes} =
             OpenAIDecisions.translate(response([%{@action | choice: "abstain"}]), binding)

    assert %{"choice" => "abstain", "reason" => "urgent"} = Jason.decode!(bytes)
  end

  test "reboot and stability facts require explicit scope and fresh evidence" do
    for {code, value} <- [{"maintenance", "expected_reboot"}, {"stability", "flapping"}] do
      fields = %{
        code => %{required: false, mappings: %{"fp" => %{key: "state", values: %{"on" => value}}}}
      }

      NotificationProviderFacts.validate!(fields)

      pin = %{
        "id" => "output:a",
        "incident_id" => "a",
        "eligible" => true,
        "context_generation" => 1,
        "context_fingerprint" => "fp"
      }

      menu = %{
        key: {{1, :individual, 1, 1}, 1, 1},
        support: [{1, %{"severity" => "CRIT"}, [pin]}]
      }

      evidence = %{
        contributions: %{
          "a" => %{generation: 1, status: "open", retired: false, stream_id: "a", health: "CRIT"}
        },
        rows: %{
          {"a", "state"} => %{
            generation: 1,
            schema_fingerprint: "fp",
            value: "on",
            expires_at: DateTime.add(@now, 6)
          }
        }
      }

      allowed = MapSet.new([{:context, code}])

      project = fn grants, seconds ->
        NotificationProviderFacts.project!(
          menu,
          fields,
          grants,
          evidence,
          DateTime.add(@now, seconds)
        )
      end

      assert project.(allowed, 5) == %{code => value}
      assert project.(MapSet.new(), 5) == %{}
      assert project.(allowed, 7) == %{}
    end
  end

  test "transport checks permission before sending and bounds each HTTP response" do
    assert {:error, :closed} = loopback("", false)

    assert {:ok, "{}"} =
             loopback(
               "200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n"
             )

    assert {:error, :limited} = loopback("429 Too Many Requests\r\nContent-Length: 0\r\n\r\n")
    assert :error = loopback("200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n{}")

    assert :error =
             loopback(
               "200 OK\r\nContent-Type: application/json\r\nContent-Length: 16385\r\n\r\n" <>
                 String.duplicate("a", 16385)
             )

    assert :error = loopback(:stall)
  end

  defp loopback(response, permit \\ true) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2000)

        case :gen_tcp.recv(socket, 0, 2000) do
          {:ok, "POST /v1/decisions " <> _} when response == :stall ->
            :gen_tcp.recv(socket, 0, 2000)

          {:ok, "POST /v1/decisions " <> _} ->
            :gen_tcp.send(socket, "HTTP/1.1 " <> response)

          other ->
            other
        end
      end)

    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
    deadline = System.monotonic_time(:millisecond) + if(response == :stall, do: 100, else: 1500)
    result = OpenAIDecisions.exchange(conn, "synthetic", "{}", deadline, fn -> permit end)
    Mint.HTTP.close(conn)
    received = Task.await(server)
    :gen_tcp.close(listener)
    if permit, do: result, else: received
  end
end
