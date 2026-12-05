# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.Listener do
  @moduledoc false

  # Phoenix dispatches sockets before application endpoint plugs. Wrap the
  # listener plug, retaining Bandit's server IDs and Phoenix's reloader.
  def child_specs(endpoint, config) do
    endpoint
    |> Bandit.PhoenixAdapter.child_specs(config)
    |> Enum.map(fn %{start: {Bandit, :start_link, [options]}} = spec ->
      options = Keyword.update!(options, :plug, &{MondekWeb.Ingress, &1})
      %{spec | start: {Bandit, :start_link, [options]}}
    end)
  end

  defdelegate server_info(endpoint, scheme), to: Bandit.PhoenixAdapter
end
