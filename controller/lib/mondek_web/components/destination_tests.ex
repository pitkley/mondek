# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.DestinationTests do
  use MondekWeb, :html

  def panel(assigns) do
    ~H"""
    <details
      id="notification-destinations"
      class="notification-disclosure"
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
    >
      <summary>
        Destination tests · {if @panel.revision,
          do: "Revision #{@panel.revision}",
          else: "File unavailable"}
      </summary>
      <div class="destination-tests">
        <div>
          <span>Check the mounted file without sending or applying changes.</span>
          <button
            type="button"
            class="pf-v6-c-button pf-m-secondary"
            id="validate-notification-config"
            phx-click="validate_file"
            disabled={@testing != nil}
          >Validate file</button>
        </div>
        <p :if={@panel.destinations != []}>
          Tests use the running configuration. Each destination can receive one test per minute, with ten seconds between tests across the installation.
        </p>
        <div :for={item <- @panel.destinations}>
          <span><strong>{item.label}</strong>
          · {item.id} · {item.transport} · {if item.active, do: "Active", else: "Inactive"}</span>
          <button
            :if={item.id != @confirming}
            id={"notification-test-#{item.id}"}
            class="pf-v6-c-button pf-m-secondary"
            type="button"
            phx-click="prepare_test"
            phx-value-id={item.id}
            disabled={not @enabled or @testing != nil}
          >Send test</button>
          <div :if={item.id == @confirming}>
            <p>Send a real test message to {item.id}? It contains no incident data.</p>
            <button type="button" class="pf-v6-c-button pf-m-secondary" phx-click="cancel_test">Cancel</button>
            <button
              type="button"
              id="confirm-notification-test"
              class="pf-v6-c-button pf-m-primary"
              phx-click="send_test"
              phx-value-id={item.id}
              disabled={not @enabled}
            >Confirm send</button>
          </div>
        </div>
        <p role="status">
          {cond do
            @testing == :validate -> "Checking file…"
            @testing -> "Sending test to #{@testing}…"
            true -> @feedback
          end}
        </p>
        <details
          :if={@panel.history != []}
          id="destination-test-history"
          phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
        >
          <summary>Recent tests</summary>
          <p :for={test <- @panel.history}>
            <strong>{test.destination_id}</strong>
            · {status(test.status)} · {Calendar.strftime(test.inserted_at, "%Y-%m-%d %H:%M:%S UTC")} · {test.actor}
            <span class="notification-secondary">Test ID {test.id}</span>
          </p>
        </details>
      </div>
    </details>
    """
  end

  def feedback({:ok, {:ok, revision, true}}),
    do: "Revision #{revision} is valid and matches the running configuration."

  def feedback({:ok, {:ok, revision, false}}),
    do: "Revision #{revision} passed validation. Restart to apply changes."

  def feedback({:ok, {:ok, status}}), do: status(status)

  def feedback({:ok, {:error, :limited}}),
    do: "Test limit reached. Wait before sending another test."

  def feedback({:ok, {:error, :paused}}), do: "Delivery is paused. No test sent."

  def feedback({:ok, {:error, :invalid}}),
    do: "Check file permissions, destination settings and active IDs."

  def feedback({:ok, {:error, :stale_notification_config}}),
    do: "Controller changed. Reconnect before trying again."

  def feedback({:ok, {:error, reason}}) when is_binary(reason), do: reason
  def feedback(_), do: "Could not confirm the result. Check recent tests."

  defp status("accepted"), do: "Receiver accepted the test."
  defp status("rejected"), do: "Receiver rejected the test."

  defp status("unsafe_template"),
    do: "No test sent. The template must render “Mondek test” in its output."

  defp status("failed_or_ambiguous"), do: "Delivery failed or could not be confirmed."
  defp status(_), do: "No confirmed outcome."
end
