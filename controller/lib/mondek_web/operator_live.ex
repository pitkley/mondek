# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OperatorLive do
  @moduledoc false
  import Phoenix.LiveView
  alias Mondek.OperatorSessions

  def page_session(conn) do
    case conn.private[:mondek_operator] do
      {id, cutoff} -> %{"operator_page" => {id, cutoff}}
      nil -> %{}
    end
  end

  def on_mount(:default, _params, session, socket) do
    if Application.fetch_env!(:mondek, :access) == :trusted_installation do
      {:cont, socket}
    else
      with {id, cutoff} <- page_proof(socket, session),
           %OperatorSessions{} = operator <- active(id, cutoff) do
        # Component events run inside the owning LiveView process and have no root
        # lifecycle hooks. Keep the receipt on that process for their event hook.
        Process.put({__MODULE__, :proof}, {id, cutoff})

        {:cont,
         socket
         |> Phoenix.Component.assign(:operator_actor, OperatorSessions.actor(operator))
         |> attach_hook(:operator_session, :handle_params, fn _, _, socket -> guard(socket) end)
         |> attach_hook(:operator_session, :handle_event, fn _, _, socket -> guard(socket) end)
         |> attach_hook(:operator_session, :handle_info, fn _, socket -> guard(socket) end)
         |> attach_hook(:operator_session, :handle_async, fn _, _, socket -> guard(socket) end)}
      else
        _ -> {:halt, expired(socket)}
      end
    end
  end

  def component(socket) do
    attach_hook(socket, :operator_session, :handle_event, fn _, _, socket -> guard(socket) end)
  end

  defp page_proof(socket, %{"operator_page" => {id, cutoff}}) do
    if connected?(socket) do
      case get_connect_info(socket, :session) do
        %{"operator_upgrade" => {^id, upgrade_cutoff}} -> {id, upgrade_cutoff}
        _ -> nil
      end
    else
      {id, cutoff}
    end
  end

  defp page_proof(_, _), do: nil

  defp guard(socket) do
    if Application.fetch_env!(:mondek, :access) == :trusted_installation do
      {:cont, socket}
    else
      with {id, cutoff} <- Process.get({__MODULE__, :proof}),
           %OperatorSessions{} = operator <- active(id, cutoff) do
        {:cont,
         Phoenix.Component.assign(socket, :operator_actor, OperatorSessions.actor(operator))}
      else
        _ -> {:halt, expired(socket)}
      end
    end
  end

  defp active(id, cutoff) do
    OperatorSessions.active(id, cutoff)
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error] -> nil
  end

  defp expired(socket), do: redirect(socket, to: "/auth/signed-out")
end
