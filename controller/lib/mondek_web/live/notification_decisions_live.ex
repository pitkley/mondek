# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationDecisionsLive do
  use MondekWeb, :live_view
  alias Mondek.NotificationDecisions, as: Decisions
  alias MondekWeb.{OperatorAccess, PreviewLayouts}

  @impl true
  def mount(_, _, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, 5000)
    {:ok, assign(socket, page_title: "Routing decisions", review: nil, feedback: nil)}
  end

  @impl true
  def handle_params(params, _, socket) do
    filter = if params["filter"] in Decisions.filters(), do: params["filter"], else: "all"

    page =
      case Integer.parse(if(is_binary(params["page"]), do: params["page"], else: "")) do
        {n, ""} when n in 1..10000 -> n
        _ -> 1
      end

    {:noreply,
     socket |> assign(filter: filter, page: page, review: nil, feedback: nil) |> refresh()}
  end

  @impl true
  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, 5000)
    {:noreply, if(socket.assigns.review, do: socket, else: refresh(socket))}
  end

  defp refresh(socket) do
    report = Decisions.list(socket.assigns.filter, socket.assigns.page)
    assign(socket, report: report, counts: report.diagnostics)
  end

  @impl true
  def handle_event("review", %{"id" => id}, socket) do
    with %{"omission" => key} <-
           Enum.find(
             socket.assigns.report.items,
             &(&1["status"] == "skipped" and to_string(&1["omission"]) == id)
           ),
         {:ok, review} <- Decisions.review(key, OperatorAccess.operator_actor(socket)) do
      {:noreply, assign(socket, review: Map.put(review, :id, key), feedback: nil)}
    else
      _ ->
        finish(
          socket,
          "This reminder is held, blocked or no longer current. No delivery was reserved."
        )
    end
  end

  def handle_event("cancel", _, socket), do: finish(socket, nil)

  def handle_event("reserve", _, %{assigns: %{review: %{id: key} = r}} = socket) do
    case Decisions.apply_review(key, r.review_token, OperatorAccess.operator_actor(socket)) do
      {:ok, %{status: "reserved", reserved: count}} ->
        finish(
          socket,
          "Delivery reserved (#{count}) for #{r.recipient} at #{r.destination}. Check delivery for acceptance."
        )

      {:ok, %{status: "due"}} ->
        finish(socket, "Already due. Ordinary delivery controls still apply.")

      _ ->
        finish(socket, "The review changed or delivery is blocked. Review again.")
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp finish(socket, text),
    do: {:noreply, socket |> assign(review: nil, feedback: text) |> refresh()}

  defp path(filter, page), do: "/notifications/decisions?filter=#{filter}&page=#{page}"

  @impl true
  def render(assigns) do
    ~H"""
    <div class="preview-shell">
      <PreviewLayouts.navigation active={:notifications} />
      <main id="main-content" class="preview-main" tabindex="-1">
        <section class="preview-list" aria-labelledby="decisions-heading">
          <.link navigate="/notifications">Notifications</.link>
          <header class="preview-heading">
            <h1 id="decisions-heading" class="pf-v6-c-title pf-m-2xl">Routing decisions</h1>
          </header>
          <p>{@counts.overdue} overdue · {@counts.waiting} omitted</p>
          <p class="preview-caption">
            Last hour · {@counts.provider_failures} provider failures · {@counts.saturated} capacity refusals · {@counts.quota_fallbacks} quota fallbacks · {@counts.rescues} manual overrides
          </p>
          <nav aria-label="Decision status" class="preview-heading">
            <.link
              :for={f <- Decisions.filters()}
              patch={path(f, 1)}
              aria-current={if f == @filter, do: "page"}
              class={["pf-v6-c-button", if(f == @filter, do: "pf-m-primary", else: "pf-m-link")]}
            >{String.capitalize(f)}</.link>
          </nav>
          <p role="status">{@feedback}</p>
          <p :if={@report.items == []}>No matching decisions.</p>
          <article
            :for={row <- @report.items}
            class="notification-list-note"
            style="overflow-wrap:anywhere"
          >
            <h2 class="pf-v6-c-title pf-m-lg">{row["recipient"]} · {row["destination"]}</h2>
            <p>
              <.link navigate={"/incidents/health/#{row["episode"]}"}>{String.capitalize(row["kind"])} incident {row[
                "episode"
              ]}</.link>
              · {row["first_eligible"]}
            </p>
            <p>
              Initial health {row["initial_health"]} · {row["requested_urgency"]} requested · Choice {row[
                "outcome"
              ] || "pending"} · {row["urgency"]} route
            </p>
            <p :if={row["deciding"]}>Decision due {row["deadline"]}</p>
            <p :if={row["status"] == "skipped"}>
              {if row["due_at"],
                do: "Due #{row["due_at"]} if still failing",
                else: "No automatic reminder"}
            </p>
            <p>
              Delivery · {row["status"]}<span :if={
                row["delivery"] && row["delivery"] != row["status"]
              }> ({row["delivery"]})</span>
              <.link :if={row["notification"]} navigate={"/notifications/#{row["notification"]}/full"}>View notification</.link>
            </p>
            <p :if={row["rescued_at"]}>Send-now requested by {row["actor"]} at {row["rescued_at"]}</p>
            <button
              :if={row["status"] == "skipped" and is_nil(@review)}
              class="pf-v6-c-button pf-m-secondary"
              phx-click="review"
              phx-value-id={row["omission"]}
            >Review send-now</button>
            <div :if={@review && @review.id == row["omission"]}>
              <p>
                Reserve up to {@review.maximum} {@review.urgency} {if @review.maximum == 1,
                  do: "delivery",
                  else: "deliveries"} to {@review.recipient} at {@review.destination} now? This bypasses the provider and replaces this reminder. Admission still checks controls.
              </p>
              <button class="pf-v6-c-button pf-m-primary" phx-click="reserve">Send now</button>
              <button class="pf-v6-c-button pf-m-link" phx-click="cancel">Cancel</button>
            </div>
          </article>
          <.link :if={@page > 1} patch={path(@filter, @page - 1)}>Previous</.link>
          <.link :if={@report.more && @page < 10000} patch={path(@filter, @page + 1)}>Next</.link>
        </section>
      </main>
    </div>
    """
  end
end
