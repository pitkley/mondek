# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ResultStability do
  use MondekWeb, :html
  import MondekWeb.EvidencePresentation, only: [time: 1, badge_text: 1, parse_time: 1]
  alias MondekWeb.PreviewDetail

  attr :id, :string, required: true
  attr :level, :integer, required: true
  attr :result, :map, required: true
  attr :now, :any, required: true

  def card(assigns) do
    state = assigns.result["stability"] || %{}

    timeline = state["timeline"] || []
    minutes = visible_minutes(timeline, assigns.now)

    assigns =
      assign(assigns,
        state: state,
        active: state["status"] == "flapping",
        minutes: minutes,
        segments: segments(timeline, assigns.now, minutes)
      )

    ~H"""
    <PreviewDetail.card id={@id} level={@level} title="Stability">
      <div class="result-stability">
        <p>
          <span :if={@active} class="pf-v6-c-label pf-m-orange">
            <span class="pf-v6-c-label__content">Flapping</span>
          </span>
          <span :if={@active}>
            since <time datetime={@state["since"]}>{time(@state["since"])}</time>
            · {Enum.map_join(@state["reasons"], " and ", &reason/1)}
          </span>
          <strong :if={!@active}>
            {if @state["status"] == "stable", do: "Stable", else: "Insufficient evidence"}
          </strong>
        </p>
        <p :if={@state["failure_episodes"]}>
          <strong>{episode_count(@state["failure_episodes"])}</strong>
          {if @state["failure_episodes"] == 1, do: "failure", else: "failures"} in the hour ending at the latest measurement.
          <span :if={@state["sample_count"] > 1}>
            Health changed between {round(@state["transition_rate"] * 100)}% of consecutive readings
            ({@state["sample_count"]} measurements).
          </span>
        </p>
        <p :if={@state["last_transition_at"]} class="preview-caption">
          Last health change
          <time datetime={@state["last_transition_at"]}>{time(@state["last_transition_at"])}</time>
        </p>
        <figure :if={@segments != []}>
          <figcaption class="preview-caption">Measured health · last {@minutes} min</figcaption>
          <svg
            width="100%"
            height="14"
            viewBox={"0 0 #{@minutes * 60} 14"}
            preserveAspectRatio="none"
            aria-hidden="true"
          >
            <rect
              :for={segment <- @segments}
              data-health={segment.health}
              x={segment.start}
              width={segment.width}
              height="14"
            >
              <title>{segment.label}</title>
            </rect>
          </svg>
          <div class="preview-caption result-stability-key">
            <span :for={health <- ~w(OK WARN CRIT)} data-health={health}>{badge_text(health)}</span>
            <span>No recorded evidence</span>
          </div>
          <details id={@id <> "-segments"} phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}>
            <summary>Health intervals</summary>
            <p :for={segment <- @segments}>{segment.label}</p>
          </details>
        </figure>
        <details
          :if={@state["history"]}
          id={@id <> "-events"}
          phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
        >
          <summary>Recent flapping events</summary>
          <p :for={event <- @state["history"]}>
            <time datetime={event["at"]}>{time(event["at"])}</time>
            · Flapping {event["event"]} · {badge_text(event["health"])}
          </p>
        </details>
      </div>
    </PreviewDetail.card>
    """
  end

  defp reason("rapid"), do: "rapid changes"
  defp reason("recurring"), do: "recurring failures"

  defp episode_count(64), do: "64+"
  defp episode_count(n), do: n

  defp visible_minutes([], _), do: 60

  defp visible_minutes(timeline, now) do
    first = parse_time(List.last(timeline)["at"])
    DateTime.diff(now, first, :microsecond) |> Kernel./(60_000_000) |> ceil() |> max(1) |> min(60)
  end

  defp segments(timeline, now, minutes) do
    from = DateTime.add(now, -minutes * 60)

    for segment <- Enum.reverse(timeline),
        start = Enum.max([from, parse_time(segment["at"])], DateTime),
        finish = Enum.min([now, parse_time(segment["until"])], DateTime),
        DateTime.before?(start, finish) do
      %{
        health: segment["health"],
        start: DateTime.diff(start, from, :microsecond) / 1_000_000,
        width: DateTime.diff(finish, start, :microsecond) / 1_000_000,
        label:
          "#{badge_text(segment["health"])} · #{Calendar.strftime(start, "%H:%M:%S")}–#{Calendar.strftime(finish, "%H:%M:%S")} UTC"
      }
    end
  end
end
