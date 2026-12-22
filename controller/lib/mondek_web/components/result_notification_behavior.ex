# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ResultNotificationBehavior do
  use MondekWeb, :html
  import MondekWeb.EvidencePresentation, only: [age: 2, badge_text: 1, humanize: 1, time: 1]
  alias MondekWeb.{NotificationDetail, PreviewDetail}

  attr :id, :string, required: true
  attr :level, :integer, required: true
  attr :behavior, :map, required: true
  attr :now, :any, required: true
  attr :notification_path, :any, required: true
  attr :incident_path, :any, required: true

  def card(assigns) do
    ~H"""
    <PreviewDetail.card
      id={@id}
      level={@level}
      title="Notification behavior"
      data-result-notifications
    >
      <div :for={recipient <- @behavior.recipients} class="result-notification">
        <div class="result-notification-summary">
          <p>
            <strong>{recipient.headline}</strong>
            <span class="preview-caption"> · {recipient.label}</span>
          </p>
          <p :for={reason <- recipient.reasons}>{reason}</p>
          <p :if={recipient.next}>{recipient.next}</p>
          <.link :if={recipient.incident_id} patch={@incident_path.(recipient.incident_id)}>
            View related incident
          </.link>
        </div>
        <PreviewDetail.facts
          :if={recipient.flap || recipient.latest || recipient.accepted}
          label={"Notification evidence for " <> recipient.label}
        >
          <%= if flap = recipient.flap do %>
            <tr>
              <th scope="row">Flapping policy</th>
              <td>
                {humanize(flap.mode)}
                <span class="preview-caption notification-secondary">
                  Flapping since <time datetime={flap.since}>{time(flap.since)}</time>
                </span>
              </td>
            </tr>
            <tr :if={
              flap.highest && (!recipient.accepted || recipient.accepted.health != flap.highest)
            }>
              <th scope="row">Highest accepted in this episode</th>
              <td>{badge_text(flap.highest)}</td>
            </tr>
            <tr :if={flap.critical}>
              <th scope="row">If Critical</th>
              <td>{flap.critical}</td>
            </tr>
            <tr>
              <th scope="row">Suppressed repeats</th>
              <td>
                {flap.suppressed} in this episode
                <.link :if={flap.suppressed_id} patch={@notification_path.(flap.suppressed_id)}>
                  View latest suppression
                </.link>
              </td>
            </tr>
          <% end %>
          <tr :if={recipient.accepted}>
            <th scope="row">Last accepted failure</th>
            <td>
              <.link patch={@notification_path.(recipient.accepted.id)}>
                {badge_text(recipient.accepted.health)} ·
                <time datetime={recipient.accepted.at}>
                  {time(recipient.accepted.at)}
                </time>
              </.link>
            </td>
          </tr>
          <tr :if={recipient.latest}>
            <th scope="row">Latest notification</th>
            <td>
              <%= if recipient.flap && recipient.flap.suppressed_id == recipient.latest.id do %>
                {NotificationDetail.status_label(recipient.latest.status)}
              <% else %>
                <.link patch={@notification_path.(recipient.latest.id)}>
                  {NotificationDetail.status_label(recipient.latest.status)}
                </.link>
              <% end %>
              <span class="preview-caption notification-secondary">
                Recorded
                <time datetime={recipient.latest.at} title={time(recipient.latest.at)}>
                  {age(recipient.latest.at, @now)}
                </time>
              </span>
              <MondekWeb.DeliveryEvidence.summaries events={recipient.latest[:delivery_events]} />
              <span :if={recipient.latest.reason} class="preview-caption notification-secondary">
                {recipient.latest.reason}
              </span>
            </td>
          </tr>
        </PreviewDetail.facts>
      </div>
    </PreviewDetail.card>
    """
  end
end
