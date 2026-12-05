# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OperatorSocket do
  @moduledoc false
  use Phoenix.LiveView.Socket
  alias Mondek.OperatorSessions

  def connect(_params, socket, %{session: %{"operator_upgrade" => {_, _} = proof}}) do
    {:ok, Phoenix.Socket.assign(socket, :operator_upgrade, proof)}
  end

  def connect(_params, socket, _info) do
    if Application.fetch_env!(:mondek, :access) == :trusted_installation,
      do: {:ok, socket},
      else: :error
  end

  defoverridable init: 1, handle_info: 2

  def init({_, %{assigns: %{operator_upgrade: {id, cutoff}}}} = state) do
    {:ok, state} = super(state)

    # Subscribe before rereading the row so logout cannot race past the socket.
    if schedule_check(id, cutoff) == :stop, do: send(self(), :operator_socket_check)
    {:ok, state}
  end

  def init(state), do: super(state)

  def handle_info(
        :operator_socket_check,
        {_, %{assigns: %{operator_upgrade: {id, cutoff}}}} = state
      ) do
    case schedule_check(id, cutoff) do
      :ok -> {:ok, state}
      :stop -> {:stop, {:shutdown, :disconnected}, state}
    end
  end

  def handle_info(message, state), do: super(message, state)

  defp schedule_check(id, cutoff) do
    # The database is authoritative even when controllers do not share PubSub.
    if OperatorSessions.active(id, cutoff) do
      remaining = max(0, cutoff * 1_000 - System.system_time(:millisecond))
      Process.send_after(self(), :operator_socket_check, min(remaining, 5_000))
      :ok
    else
      :stop
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> :stop
  end
end
