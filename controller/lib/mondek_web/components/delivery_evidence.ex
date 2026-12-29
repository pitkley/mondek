# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.DeliveryEvidence do
  @moduledoc "Destination outcomes for a single notification event, shared across inspection surfaces."
  use MondekWeb, :html
  alias MondekWeb.{EvidencePresentation, PreviewDetail}
  alias Phoenix.LiveView.JS

  attr :events, :any, required: true
  attr :show_comparison, :boolean, default: true

  def summaries(assigns) do
    ~H"""
    <%= for event <- @events || [] do %>
      <span
        data-delivery-summary={event["id"]}
        class="preview-caption notification-secondary"
      >
        {event["summary"]}
      </span>
      <.comparison :if={@show_comparison && event["comparison"]} record={event["comparison"]} />
    <% end %>
    """
  end

  defp via("case"), do: "Case batch"
  defp via("burst"), do: "Routine summary"
  defp via(_), do: "Direct"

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
        <.comparison :if={event["comparison"]} record={event["comparison"]} />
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
                  · {via(attempt["via"])} · {EvidencePresentation.badge_text(attempt["status"])}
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

  attr :record, :map, required: true

  def comparison(assigns) do
    ~H"""
    <details
      class="delivery-comparison"
      data-routing-comparison
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary>
        {if @record["live"], do: "Recipient routing", else: "Routing comparison"} · {comparison_title(
          @record
        )}
      </summary>
      <p class="preview-caption">
        Policy {@record["policy_revision"]}
        <span :if={
          @record["checked_revision"] && @record["checked_revision"] != @record["policy_revision"]
        }>
          · Checked against policy {@record["checked_revision"]}
        </span>
        <span :if={@record["evaluated_at"]}> · Evaluated {EvidencePresentation.time(
          @record["evaluated_at"]
        )}</span>
      </p>
      <p :if={!@record["live"]} class="preview-caption">
        Preview only. Installation settings control delivery.
      </p>
      <p :if={@record["reason"]}>{label(@record["reason"])}</p>
      <div
        :for={row <- @record["recipients"]}
        data-routing-recipient={row["recipient"]}
        class="delivery-message"
      >
        <strong>{row["recipient"]}</strong>
        <div :for={group <- row["groups"]}>
          <div :if={group["choice"]}>Original choice · {route(group["choice"])}</div>
          <div>Latest result · {label(group["result"]["status"])}{explanation(group)}</div>
          <div :if={group["fact_count"] > 1} class="preview-caption">{group["fact_count"]} facts</div>
        </div>
        <div :if={row["gates"] != []} class="preview-caption">
          Controls · {Enum.map_join(row["gates"], ", ", &label/1)}
        </div>
        <div :if={row["more_groups"]} class="preview-caption">
          Additional routing decisions omitted.
        </div>
      </div>
    </details>
    """
  end

  defp comparison_title(%{"status" => "pending"}), do: "Awaiting evaluation"
  defp comparison_title(%{"status" => "not_compared"}), do: "Native handling"
  defp comparison_title(%{"recipients" => []}), do: "No recipient"
  defp comparison_title(%{"recipients" => [row]}), do: row["recipient"]
  defp comparison_title(record), do: "#{length(record["recipients"])} recipients"

  defp explanation(%{"result" => result, "choice" => choice}) do
    cond do
      result["reason"] && (result == choice or is_nil(result["urgency"])) ->
        " · " <> label(result["reason"])

      result != choice ->
        " · " <> route(result)

      true ->
        ""
    end
  end

  defp route(action) do
    [
      action["urgency"] && label(action["urgency"]),
      action["origin"] != "unspecified" && action["origin"] && label(action["origin"]),
      action["override_id"],
      if(action["source_check"] && action["origin"] != "source_check",
        do: "Check requested " <> label(action["source_check"])
      ),
      if(action["source_output"] && action["origin"] != "source_output",
        do: "Output requested " <> label(action["source_output"])
      ),
      if(action["rule_id"],
        do: "Rule " <> action["rule_id"],
        else: action["destinations"] != [] && "Fallback"
      ),
      action["protected"] && "Protected",
      action["destinations"] != [] && Enum.join(action["destinations"], ", "),
      action["reason"] && label(action["reason"])
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp label("source_check"), do: "Check preference"
  defp label("source_output"), do: "Output preference"
  defp label("no_current_grant"), do: "Access no longer granted"
  defp label("not_compared"), do: "Native handling"
  defp label(value), do: value |> String.replace("_", " ") |> String.capitalize()
end
