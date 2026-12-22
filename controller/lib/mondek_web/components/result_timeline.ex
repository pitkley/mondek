# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.ResultTimeline do
  @moduledoc "Small, fixed pages of result activity, shared by both investigation surfaces."
  use Phoenix.LiveComponent
  import MondekWeb.EvidencePresentation, only: [time: 1, badge_text: 1, humanize: 1]
  alias MondekWeb.{PreviewDetail, PreviewPagination}

  @size 8
  @categories [
    {"all", "All events"},
    {"measurements", "Measurements"},
    {"incidents", "Incidents and qualification"},
    {"stability", "Flapping"},
    {"controls", "Controls"},
    {"notifications", "Notifications"}
  ]

  @impl true
  def update(assigns, socket) do
    changed = socket.assigns[:stream_id] != assigns.result["id"]
    socket = assign(socket, assigns)

    cond do
      changed ->
        {:ok,
         socket
         |> assign(
           stream_id: assigns.result["id"],
           category: "all",
           page: 1,
           categories: @categories,
           size: @size
         )
         |> refresh()}

      socket.assigns.page == 1 and DateTime.diff(assigns.now, socket.assigns.as_of) >= 15 ->
        {:ok, refresh(socket)}

      true ->
        {:ok, socket}
    end
  end

  @impl true
  def handle_event("filter", %{"category" => category}, socket) do
    if List.keymember?(@categories, category, 0),
      do: {:noreply, socket |> assign(category: category) |> display(1)},
      else: {:noreply, socket}
  end

  def handle_event("page", %{"page" => page}, socket)
      when is_binary(page) and byte_size(page) <= 4 do
    case Integer.parse(page) do
      {number, ""} when number > 0 -> {:noreply, display(socket, number)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("refresh", _, socket), do: {:noreply, refresh(socket)}
  def handle_event(_, _, socket), do: {:noreply, socket}

  defp refresh(socket) do
    snapshot = Mondek.ResultTimeline.load(socket.assigns.stream_id, socket.assigns.now)
    socket |> assign(snapshot: snapshot, as_of: socket.assigns.now) |> display(1)
  end

  defp display(socket, number) do
    category = socket.assigns.category

    events =
      Enum.filter(socket.assigns.snapshot.events, &(category == "all" or &1.category == category))

    total = length(events)
    page = min(number, max(1, ceil(total / @size)))

    assign(socket,
      page: page,
      total: total,
      visible: Enum.slice(events, (page - 1) * @size, @size)
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} data-result-timeline>
      <PreviewDetail.card id={@id <> "-events"} level={@level} title="Investigation timeline">
        <div class="result-timeline">
          <form id={@id <> "-filter"} phx-change="filter" phx-target={@myself}>
            <label for={@id <> "-category"}>Show</label>
            <select id={@id <> "-category"} name="category">
              <option :for={{key, label} <- @categories} value={key} selected={key == @category}>
                {label}
              </option>
            </select>
            <button
              type="button"
              class="pf-v6-c-button pf-m-link"
              phx-click="refresh"
              phx-target={@myself}
            >Refresh</button>
          </form>
          <p class="preview-caption">
            Newest controller activity first · as of {time(@as_of)}.
            <span :if={@page > 1}>Refresh to see newer activity.</span>
            <span :if={@snapshot.bounded}>Only recent records are shown.</span>
            <span :if={@snapshot.omitted_suppressions > 0}>
              {Mondek.FlapHistory.caption(@snapshot.omitted_suppressions)}
            </span>
            Retained history may have gaps.
          </p>
          <p :if={@total == 0} class="preview-empty">No retained events in this category.</p>
          <ol :if={@total > 0}>
            <li :for={e <- @visible} data-timeline-event={e.type} data-evidence-id={e.id}>
              <time class="preview-caption" datetime={DateTime.to_iso8601(e.at)}>{time(e.at)}</time>
              <strong>{title(e)}</strong>
              <span :if={e[:channel]}>{e.channel}<span :if={e.type == :attempt && e[:health]}> · {badge_text(
                e.health
              )}</span></span>
              <span :if={e[:source]}>Measured {time(e.source)}</span>
              <span :if={e[:gap]} data-measurement-gap>Evidence gap since {time(e.gap)}</span>
              <span :if={e[:started] && e.started != e.at}>Attempt began {time(e.started)}</span>
              <span :if={e[:until] && e.kind == "acknowledgement"}>Scheduled until {time(e.until)}</span>
              <span :if={e[:reason]}>{humanize(e.reason)}</span>
              <span :if={e[:shared]}>Shared condition</span>
              <MondekWeb.DeliveryEvidence.summaries events={e[:delivery_events]} />
              <.evidence
                :if={e.link}
                link={e.link}
                reading={@snapshot.readings[e.observation]}
                dom_id={"#{@id}-#{e.type}-#{e.id}"}
                incident_path={@incident_path}
                notification_path={@notification_path}
              />
            </li>
          </ol>
          <PreviewPagination.pagination
            page={@page}
            size={@size}
            total={@total}
            label="Investigation events"
            event="page"
            target={@myself}
          />
        </div>
      </PreviewDetail.card>
    </div>
    """
  end

  defp evidence(assigns) do
    ~H"""
    <%= case @link do %>
      <% {:measurement, id} -> %>
        <details id={@dom_id} phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}>
          <summary>View measurement</summary>
          <p>Observation {id}</p>
          <%= if @reading do %>
            <p>Generation {@reading.generation} · Sequence {@reading.sequence}</p>
            <p>Received {time(@reading.received_at)}</p>
            <p :if={@reading.reading["source_at"]}>Measured {time(@reading.reading["source_at"])}</p>
            <p :if={@reading.reading["summary"]}>{@reading.reading["summary"]}</p>
          <% else %>
            <p>Outside the recent measurement window.</p>
          <% end %>
        </details>
      <% {:incident,id} -> %>
        <.link patch={@incident_path.(id)}>Open incident record</.link>
      <% {:notification,id} -> %>
        <.link patch={@notification_path.(id)}>Open notification · {String.slice(id, 0, 8)}</.link>
      <% {:maintenance,id} -> %>
        <.link navigate={"/maintenance/#{id}/full"}>Open maintenance record</.link>
      <% {:case,id} -> %>
        <.link navigate={"/incidents/cases/#{id}"}>Open case record</.link>
    <% end %>
    """
  end

  defp title(%{type: :measurement, health: nil}), do: "Result missing from execution"
  defp title(%{type: :measurement, health: health}), do: "Reported #{badge_text(health)}"
  defp title(%{type: :qualified, health: health}), do: "Qualified health · #{badge_text(health)}"
  defp title(%{type: :opened, shared: true}), do: "Contribution opened"
  defp title(%{type: :closed, shared: true}), do: "Contribution closed"
  defp title(%{type: :opened}), do: "Incident opened"
  defp title(%{type: :closed}), do: "Incident closed"
  defp title(%{type: :acknowledgement, kind: "acknowledgement"}), do: "Acknowledged"
  defp title(%{type: :acknowledgement}), do: "Acknowledgement ended"
  defp title(%{type: :maintenance_started, name: name}), do: "Maintenance started · #{name}"
  defp title(%{type: :maintenance_ended, name: name}), do: "Maintenance ended · #{name}"
  defp title(%{type: :maintenance_cancelled, name: name}), do: "Maintenance cancelled · #{name}"

  defp title(%{type: :flap, kind: kind, health: health}),
    do: "Flapping #{kind} · #{badge_text(health)}"

  defp title(%{type: :suppressed, policy: "flapping"}), do: "Notification suppressed · Flapping"
  defp title(%{type: :suppressed}), do: "Notification suppressed"

  defp title(%{type: :queued, kind: kind}),
    do: "Notification queued · #{MondekWeb.NotificationDetail.event(kind)}"

  defp title(%{type: :attempt, kind: kind, batch: batch}) do
    subject =
      case batch do
        nil -> "Notification"
        "failure" -> "Case batch"
        _ -> "Case batch closure"
      end

    outcome =
      case kind do
        "accepted" -> "Receiver accepted"
        "started" -> "Attempt started"
        _ -> "Delivery failed or uncertain"
      end

    "#{subject} · #{outcome}"
  end
end
