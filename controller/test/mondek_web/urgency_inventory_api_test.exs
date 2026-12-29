# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.UrgencyInventoryAPITest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import OpenApiSpex.TestAssertions
  alias Mondek.CoverageFixtures, as: F

  @endpoint MondekWeb.Endpoint
  @moduletag :empty_source_fixture
  @inventory "/api/v1/runner/inventory"
  @path @inventory <> "/urgency-v1"
  @feature "notification_urgency_v1"

  setup do
    previous = Application.fetch_env(:mondek, :notification_urgency_v1)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:mondek, :notification_urgency_v1, value)
        :error -> Application.delete_env(:mondek, :notification_urgency_v1)
      end
    end)

    plain = F.publication([F.candidate(F.check())])

    declared =
      plain
      |> put_in(["checks", Access.at(0), "urgency"], %{"warn" => "routine"})
      |> put_in(["checks", Access.at(0), "outputs", Access.at(0), "urgency"], %{
        "crit" => "immediate"
      })

    control = control(Map.take(plain, ~w(installation_id session_id boot)))
    {:ok, plain: plain, declared: declared, control: control}
  end

  test "disabled support neither acknowledges declarations nor advertises the feature", ctx do
    Application.put_env(:mondek, :notification_urgency_v1, false)
    assert request(@path, ctx.declared, 409)["error"]["code"] == "urgency_unavailable"
    refute request("/api/v1/runner/control", ctx.control, 200)["features"]
    refute request(@inventory, ctx.plain, 200)["admitted_features"]
  end

  test "the first inventory can precede control and its receipt survives a retry", ctx do
    Application.put_env(:mondek, :notification_urgency_v1, true)
    assert request(@inventory, ctx.declared, 422)["error"]["message"] =~ "reserved"
    assert request(@path, ctx.plain, 422)["error"]["message"] =~ "nonempty"

    for bad <- [nil, %{"warn" => "unspecified"}, %{"loss" => "routine"}] do
      request(@path, put_in(ctx.declared, ["checks", Access.at(0), "urgency"], bad), 422)
    end

    assert %{"accepted_checks" => 1, "admitted_features" => [@feature]} =
             receipt = request(@path, ctx.declared, 200)

    assert receipt["inventory_revision"] == ctx.declared["inventory_revision"]
    assert request(@path, ctx.declared, 200) == receipt
    assert request("/api/v1/runner/control", ctx.control, 200)["features"] == [@feature]
  end

  test "the dedicated inventory path accepts through 4 MiB", ctx do
    Application.put_env(:mondek, :notification_urgency_v1, true)
    body = Jason.encode!(ctx.declared)
    padded = body <> :binary.copy(" ", 4_194_304 - byte_size(body))
    assert request(@path, padded, 200)["accepted_checks"] == 1
    assert request(@path, padded <> " ", 413)["error"]["code"] == "http_413"
  end

  test "optional feature discovery never pushes a legacy control response over 4 MiB" do
    alias MondekWeb.API.Response
    empty = %{"padding" => "", "features" => [@feature]}
    budget = 4_194_304 - byte_size(Jason.encode!(empty))
    full = %{"padding" => :binary.copy("x", budget), "features" => [@feature]}
    assert Response.encode_reply("/api/v1/runner/control", full) == Jason.encode!(full)
    larger = Map.update!(full, "padding", &(&1 <> "x"))

    assert Response.encode_reply("/api/v1/runner/control", larger) ==
             Jason.encode!(Map.delete(larger, "features"))
  end

  defp request(path, payload, status) do
    body = if is_binary(payload), do: payload, else: Jason.encode!(payload)

    conn =
      build_conn()
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> post(path, body)

    response = json_response(conn, status)
    if status == 200, do: assert_operation_response(conn)
    response
  end
end
