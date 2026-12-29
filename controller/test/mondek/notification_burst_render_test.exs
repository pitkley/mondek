# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBurstRenderTest do
  use ExUnit.Case, async: true
  alias Mondek.{NotificationDelivery, NotificationTemplate, WebhookNotification}

  @id "00000000-0000-4000-8000-000000000001"
  @at ~U[2026-01-01 00:00:00.000000Z]
  @origin "https://example.invalid"
  defp row(:email),
    do: %{
      id: @id,
      inserted_at: @at,
      destination: "mailto:a@example.invalid",
      payload: %{"email" => %{"public_url" => @origin, "from" => "b@example.invalid"}}
    }

  defp row(renderer) do
    template =
      if renderer == :teams, do: NotificationTemplate.load!(WebhookNotification.teams_path())

    %{
      id: @id,
      inserted_at: @at,
      destination: "webhook:a",
      payload: %{"webhook_delivery" => %{"public_url" => @origin, "template" => template}}
    }
  end

  defp doc(n, padding, direction) do
    members =
      for index <- 1..n do
        source = %{
          "kind" => "health",
          "check_key" => "same" <> padding,
          "output_key" => "output",
          "source_id" => "source",
          "runner_id" => "runner-#{index}!"
        }

        %{
          "contributors" => [source],
          "kind" => if(direction == "failure", do: "firing", else: direction),
          "health" => if(direction == "failure", do: if(index == 1, do: "WARN", else: "CRIT"))
        }
      end

    %{
      "version" => 1,
      "id" => @id,
      "kind" => "routine_burst",
      "direction" => direction,
      "members" => members,
      "count" => n
    }
  end

  defp render(type, doc), do: NotificationDelivery.render_group(row(type), Jason.encode!(doc))

  defp card(doc) do
    assert {:ok, row} = render(:teams, doc)
    body = row.payload["webhook_delivery"]["body"]

    [title, summary, facts | _] =
      get_in(Jason.decode!(body), ["attachments", Access.at(0), "content", "body"])

    {byte_size(body), title["text"], summary["text"], Enum.map(facts["facts"], & &1["value"])}
  end

  test "singleton measurement checks actual rendered sizes without allowing a one-member send" do
    bytes = fn padding -> Mondek.NotificationProjection.body(doc(1, padding, "failure")) end
    small = bytes.("")

    refute NotificationDelivery.oversized_singleton?(
             row(:teams),
             Jason.encode!(doc(1, "", "failure") |> Map.put("members", [%{}])),
             1
           )

    refute NotificationDelivery.oversized_singleton?(row(:json), small, byte_size(small))
    assert NotificationDelivery.oversized_singleton?(row(:json), small, byte_size(small) - 1)
    assert NotificationDelivery.oversized_singleton?(row(:email), small, byte_size(small))
    refute NotificationDelivery.oversized_singleton?(row(:teams), small, 262_144)

    for padding <- [String.duplicate("x", 4001), String.duplicate("👨‍👩‍👧‍👦", 1000)] do
      body = bytes.(padding)
      assert NotificationDelivery.oversized_singleton?(row(:teams), body, 262_144)
      assert {:error, :unsafe_projection} = NotificationDelivery.render_group(row(:teams), body)
    end
  end

  test "rendered overflow stays distinct from a broken template" do
    doc = doc(1, String.duplicate("x", 3000), "failure")
    body = Mondek.NotificationProjection.body(doc)
    large = List.duplicate(%{"$ref" => "notification.summary"}, 90)
    target = put_in(row(:teams), [:payload, "webhook_delivery", "template"], large)
    assert NotificationDelivery.oversized_singleton?(target, body, 262_144)
    invalid = put_in(target, [:payload, "webhook_delivery", "template"], %{"$ref" => "missing"})
    refute NotificationDelivery.oversized_singleton?(invalid, body, 262_144)

    assert {:error, :webhook_template_failed} =
             NotificationDelivery.render_group(invalid, Jason.encode!(doc(2, "", "failure")))
  end

  test "email and JSON include every distinct selector beyond 20 members" do
    for n <- [21, 100] do
      doc = doc(n, String.duplicate("é", 210), "failure")
      assert {:ok, row} = render(:email, doc)
      [_, body] = String.split(row.payload["email"]["message"], "\r\n\r\n")
      text = Base.decode64!(body, ignore: :whitespace)
      for i <- 1..n, do: assert(text =~ "runner-#{i}!")
      assert {:ok, raw} = render(:json, doc)
      assert Jason.decode!(raw.payload["webhook_delivery"]["body"]) == doc
      assert {:error, :unsafe_projection} = render(:json, Map.put(doc, "count", n - 1))
    end
  end

  test "Teams reports only the listed outcome and retains the complete summary" do
    for {direction, health, reason} <- [
          {"failure", "Mixed WARN and CRIT", "Open"},
          {"withdrawal", "Unknown", "Monitoring withdrawn"},
          {"measured_recovery", "OK", "Recovered"},
          {"closure", "Unknown", "Closed without confirmed recovery"}
        ] do
      {_, _, summary, facts} = card(doc(21, "🏠", direction))
      assert health in facts
      assert reason in facts
      for i <- 1..21, do: assert(summary =~ "runner-#{i}!")
    end
  end

  defp pad(doc, text),
    do:
      update_in(
        doc,
        ["members", Access.at(0), "contributors", Access.at(0), "check_key"],
        &(&1 <> text)
      )

  test "Teams limits complete encoded bytes independently of graphemes" do
    base = doc(2, String.duplicate("👨‍👩‍👧‍👦", 450), "failure")
    {bytes, _, _, _} = card(base)

    for size <- [23999, 24000] do
      assert {^size, _, _, _} = card(pad(base, String.duplicate("a", size - bytes)))
    end

    assert {:error, :projection_too_large} =
             render(:teams, pad(base, String.duplicate("a", 24001 - bytes)))

    ascii = doc(2, "", "failure")
    {_, _, summary, _} = card(ascii)
    full = pad(ascii, String.duplicate("x", 4000 - String.length(summary)))
    {_, _, text, _} = card(full)
    assert String.length(text) == 4000
    assert {:error, :projection_too_large} = render(:teams, pad(full, "x"))
  end
end
