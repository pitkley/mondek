# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.FlappingPolicyLiveTest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Mondek.FlappingPolicy
  @endpoint MondekWeb.Endpoint

  test "suppresses by default and persists every installation-wide policy across views" do
    assert FlappingPolicy.mode() == "suppress_repeats"
    {:ok, view, _} = live(build_conn(), "/notifications")
    assert has_element?(view, "#flapping-policy summary", "Suppress repeats")

    for mode <- ~w(observe notify suppress_repeats) do
      view |> form("#flapping-form", mode: mode) |> render_change()
      send(view.pid, :tick)
      assert has_element?(view, "#flapping-form input[value=#{mode}][checked]")
      view |> form("#flapping-form", mode: mode) |> render_submit()
      assert has_element?(view, "#flapping-form [role=status]", "saved for this installation")
      assert FlappingPolicy.mode() == mode
      {:ok, other, _} = live(build_conn(), "/notifications")
      assert has_element?(other, "#flapping-form input[value=#{mode}][checked]")
    end
  end

  test "stale drafts cannot overwrite first or subsequent saves and invalid values are rejected" do
    {:ok, view, _} = live(build_conn(), "/notifications")

    for {revision, mode} <- [{0, "observe"}, {1, "suppress_repeats"}] do
      view |> form("#flapping-form", mode: "notify") |> render_change(%{"_unused_revision" => ""})
      assert :ok == FlappingPolicy.save(mode, revision)
      send(view.pid, :tick)
      assert has_element?(view, "#flapping-form input[value=notify][checked]")
      view |> form("#flapping-form", mode: "notify") |> render_submit()
      assert has_element?(view, "#flapping-form [role=status]", "changed elsewhere")
      assert has_element?(view, "#flapping-form input[value=#{mode}][checked]")
      assert FlappingPolicy.mode() == mode
    end

    render_submit(view, "save_flapping", %{"mode" => "unknown", "revision" => "2"})
    assert has_element?(view, "#flapping-form [role=status]", "Choose a listed")
    assert {:error, :invalid} == FlappingPolicy.save("unknown", 2)
    assert %{mode: "suppress_repeats", revision: 2} == FlappingPolicy.current()
  end
end
