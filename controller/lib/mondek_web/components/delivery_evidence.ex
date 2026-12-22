# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.DeliveryEvidence do
  @moduledoc "Destination outcomes for a single notification event, shared across inspection surfaces."
  use MondekWeb, :html
  alias MondekWeb.{EvidencePresentation, PreviewDetail}
  alias Phoenix.LiveView.JS

  attr :events, :any, required: true

  def summaries(assigns) do
    ~H"""
    <span
      :for={event <- @events || []}
      data-delivery-summary={event["id"]}
      class="preview-caption notification-secondary"
    >
      {event["summary"]}
    </span>
    """
  end

  attr :notice, :map, required: true
  attr :level, :integer, required: true
  attr :notification_path, :any, required: true
  attr :id_prefix, :string, required: true

  def detail(assigns) do
    ~H"""
    <PreviewDetail.card
      :if={@notice["delivery_events"] not in [nil, []]}
      id={@id_prefix <> "notification-destination-outcomes"}
      level={@level}
      title="Delivery across destinations"
    >
      <div :for={event <- @notice["delivery_events"]} data-delivery-event={event["id"]}>
        <div class="delivery-event-summary">
          <strong data-delivery-summary={event["id"]}>{event["summary"]}</strong>
          <span :if={length(@notice["delivery_events"]) > 1} class="preview-caption">
            Event {String.slice(event["id"], 0, 8)}
          </span>
        </div>
        <details
          :for={{dest, index} <- Enum.with_index(event["destinations"] || [])}
          data-delivery-destination={dest["id"] || "legacy"}
          class="notification-disclosure"
          id={"#{@id_prefix}receiver-#{event["id"]}-#{index}"}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary>
            <strong>{dest["label"] || dest["id"] || "Original receiver"}</strong>
            · {EvidencePresentation.badge_text(dest["status"])}
          </summary>
          <div class="delivery-receiver-evidence">
            <p :if={dest["reason"]}>{dest["reason"]}</p>
            <div :for={message <- dest["messages"] || []} class="delivery-message">
              <strong>
                <%= if message["id"] == @notice["id"] do %>
                  This notification
                <% else %>
                  <.link patch={@notification_path.(message["id"])}>
                    View notification · {String.slice(message["id"], 0, 8)}
                  </.link>
                <% end %>
                · Version {message["version"]} · {EvidencePresentation.badge_text(message["status"])}
              </strong>
              <p :if={message["remaining_attempts"] != nil}>
                Unused attempt budget · {message["remaining_attempts"]}
              </p>
              <p :if={message["next_action"]}>
                {message["next_action"]}
                <time :if={message["next_at"]} datetime={message["next_at"]}>{EvidencePresentation.time(
                  message["next_at"]
                )}</time>
              </p>
              <p :if={message["deadline"]}>
                Delivery deadline · {EvidencePresentation.time(message["deadline"])}
              </p>
              <ul :if={message["attempts"] not in [nil, []]} aria-label="Receiver attempts">
                <li :for={attempt <- message["attempts"]}>
                  <time datetime={attempt["started_at"]}>{EvidencePresentation.time(
                    attempt["started_at"]
                  )}</time>
                  · {if attempt["via"] == "case", do: "Case batch", else: "Direct"} · {EvidencePresentation.badge_text(
                    attempt["status"]
                  )}
                </li>
              </ul>
              <p :if={message["more_attempts"]} class="preview-caption">
                Only the latest attempts are shown here.
              </p>
            </div>
            <p :if={dest["more_messages"]} class="preview-caption">
              Additional messages omitted from this summary.
            </p>
          </div>
        </details>
      </div>
    </PreviewDetail.card>
    """
  end
end
