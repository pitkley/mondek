# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationsLive do
  use MondekWeb, :live_view
  alias Mondek.NotificationTests
  alias Mondek.{FlappingPolicy, Monitoring, NotificationFilters}

  alias MondekWeb.{
    BrowserNavigation,
    InvestigationStack,
    InvestigationTrail,
    NotificationDetail,
    NotificationNavigation,
    PreviewFilters,
    PreviewLayouts,
    ScalarFilterPicker
  }

  @policies [
    {"suppress_repeats", "Suppress repeats",
     "Announce flapping and stabilization. Keep severity escalations and suppress repeated failures and recoveries."},
    {"notify", "Notify", "Announce flapping and stabilization alongside ordinary notifications."},
    {"observe", "Observe", "Show flapping in Checks and keep ordinary notifications unchanged."}
  ]

  @impl true
  def mount(_, _, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, 2_000)

    {:ok,
     assign(socket,
       filters: NotificationFilters.params(%{}),
       filter_picker: nil,
       policy: nil,
       policy_draft: nil,
       policy_feedback: nil,
       test_feedback: nil,
       confirming: nil,
       testing: nil,
       now: Monitoring.now(),
       page_title: "Notifications"
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    local = URI.parse(uri)
    return_to = BrowserNavigation.return_path(params["return_to"])

    origin_filters =
      if return_to && URI.parse(return_to).path == "/notifications",
        do: URI.decode_query(URI.parse(return_to).query || ""),
        else: %{}

    filters = NotificationFilters.params(Map.merge(origin_filters, params))

    identity =
      case Ecto.UUID.cast(params["id"]) do
        {:ok, id} -> {"notification", id}
        _ -> nil
      end

    direct_full = String.ends_with?(local.path, "/full")
    initial = if direct_full, do: [], else: List.wrap(identity)

    {:noreply,
     socket
     |> assign(
       filters: filters,
       confirming: nil,
       return_to: return_to,
       back:
         if(params["id"] && return_to, do: return_to, else: NotificationNavigation.path(filters)),
       filter_picker: if(filters == socket.assigns.filters, do: socket.assigns.filter_picker),
       raw_params: params,
       host: local.path <> if(local.query, do: "?" <> local.query, else: ""),
       initial_trail: initial,
       investigation_root: if(direct_full, do: identity),
       full_page:
         (direct_full && !is_nil(identity)) ||
           !is_nil(InvestigationTrail.promoted(params, initial)),
       selection: InvestigationTrail.selection(params, initial),
       invalid_identity: params["id"] && is_nil(identity)
     )
     |> refresh()}
  end

  @impl true
  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, 2_000)
    {:noreply, refresh(socket)}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{selection: "", full_page: false}} = socket)
      when event in ["edit_flapping", "save_flapping"] and is_map(params) do
    revision = socket.assigns.policy.revision
    mode = params["mode"]

    cond do
      params["revision"] != to_string(revision) ->
        policy_result(socket, {:error, :stale})

      !List.keymember?(@policies, mode, 0) ->
        policy_result(socket, {:error, :invalid})

      event == "edit_flapping" ->
        {:noreply, assign(socket, policy_draft: mode, policy_feedback: nil)}

      true ->
        policy_result(socket, FlappingPolicy.save(mode, revision))
    end
  end

  def handle_event("search", %{"search" => value}, socket),
    do: patch_filters(socket, %{"search" => ScalarFilterPicker.text(value)})

  def handle_event("filter_open", %{"field" => field}, socket) do
    case picker(field, "") do
      nil ->
        {:noreply, socket}

      draft ->
        {:noreply,
         assign(socket,
           filter_picker: %{
             draft
             | value:
                 if(socket.assigns.filters[field],
                   do:
                     ScalarFilterPicker.label(
                       NotificationFilters.choices(field),
                       socket.assigns.filters[field]
                     ),
                   else: ""
                 )
           }
         )}
    end
  end

  def handle_event("filter_close", %{"reopen" => true}, socket), do: {:noreply, ready(socket)}
  def handle_event("filter_close", _, socket), do: {:noreply, assign(socket, filter_picker: nil)}

  def handle_event(
        "filter_remove_edit",
        _,
        %{assigns: %{filter_picker: %{field: field}}} = socket
      ),
      do:
        patch_filters(ready(socket), %{
          field => if(field == "notification_status", do: "all", else: "")
        })

  def handle_event("filter_remove", %{"field" => field}, socket) do
    if field == "search" || List.keymember?(NotificationFilters.fields(), field, 0),
      do:
        patch_filters(ready(socket), %{
          field => if(field == "notification_status", do: "all", else: "")
        }),
      else: {:noreply, socket}
  end

  def handle_event(
        event,
        %{"search" => value},
        %{assigns: %{filter_picker: %{field: field}}} = socket
      )
      when event in ["filter_query", "filter_first"] do
    draft = picker(field, value)

    case {event, draft.options} do
      {"filter_first", [option | _]} -> patch_filters(ready(socket), %{field => option.key})
      _ -> {:noreply, assign(socket, filter_picker: draft)}
    end
  end

  def handle_event(
        "filter_select",
        %{"key" => key},
        %{assigns: %{filter_picker: %{field: field, options: options}}} = socket
      ) do
    if Enum.any?(options, &(&1.key == key)),
      do: patch_filters(ready(socket), %{field => key}),
      else: {:noreply, socket}
  end

  def handle_event(
        "validate_file",
        _,
        %{assigns: %{selection: "", full_page: false, testing: nil, panel: %{}}} = socket
      ) do
    {:noreply,
     socket
     |> assign(testing: :validate, confirming: nil, test_feedback: nil)
     |> start_async(:receiver_check, fn -> NotificationTests.validate_file() end)}
  end

  def handle_event(
        "prepare_test",
        %{"id" => id},
        %{
          assigns: %{
            selection: "",
            full_page: false,
            testing: nil,
            panel: %{destinations: entries}
          }
        } = socket
      ) do
    if Enum.any?(entries, &(&1.id == id)) and Mondek.NotificationDelivery.enabled?(),
      do: {:noreply, assign(socket, confirming: id, test_feedback: nil)},
      else: {:noreply, socket}
  end

  def handle_event("cancel_test", _, socket), do: {:noreply, assign(socket, confirming: nil)}

  def handle_event(
        "send_test",
        %{"id" => id},
        %{assigns: %{selection: "", full_page: false, testing: nil, confirming: id}} = socket
      )
      when is_binary(id) do
    actor = MondekWeb.OperatorAccess.operator_actor(socket)

    {:noreply,
     socket
     |> assign(testing: id, confirming: nil)
     |> start_async(:receiver_check, fn -> NotificationTests.send_test(id, actor) end)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:receiver_check, result, socket) do
    {:noreply,
     assign(socket,
       routing_health:
         if(Mondek.NotificationPolicy.live?(), do: Mondek.NotificationRoutingHealth.status()),
       capacity: Mondek.NotificationTransactions.status(),
       panel: NotificationTests.panel(),
       testing: nil,
       test_feedback: MondekWeb.DestinationTests.feedback(result)
     )}
  end

  defp policy_result(socket, result) do
    message =
      case result do
        :ok ->
          "Flapping settings saved for this installation."

        {:error, :stale} ->
          "Settings changed elsewhere. Review the current selection before saving."

        {:error, :invalid} ->
          "Choose a listed notification behavior."
      end

    {:noreply,
     assign(socket, policy: FlappingPolicy.current(), policy_draft: nil, policy_feedback: message)}
  end

  defp picker(field, value),
    do:
      ScalarFilterPicker.draft(
        NotificationFilters.fields(),
        &NotificationFilters.choices/1,
        field,
        value
      )

  defp ready(socket),
    do: socket |> assign(filter_picker: nil) |> push_event("preview-filter-ready", %{})

  defp patch_filters(socket, changes) do
    current = socket.assigns.filters
    proposed = current |> Map.merge(changes) |> NotificationFilters.params()

    if Map.drop(proposed, ["notification_page"]) == Map.drop(current, ["notification_page"]) do
      {:noreply, socket}
    else
      filters = Map.delete(proposed, "notification_page")
      {:noreply, push_patch(socket, to: NotificationNavigation.path(filters))}
    end
  end

  defp refresh(socket) do
    now = Monitoring.now()
    snapshot = Monitoring.delivery_inspection(socket.assigns.filters, now)

    policy =
      if socket.assigns.policy_draft, do: socket.assigns.policy, else: FlappingPolicy.current()

    assign(socket,
      routing_health:
        if(Mondek.NotificationPolicy.live?(), do: Mondek.NotificationRoutingHealth.status()),
      capacity: Mondek.NotificationTransactions.status(),
      panel: NotificationTests.panel(),
      policy: policy,
      policy_feedback: if(policy == socket.assigns.policy, do: socket.assigns.policy_feedback),
      now: now,
      snapshot: snapshot,
      page: snapshot["notification_page"],
      fields: NotificationFilters.fields(),
      chips:
        ScalarFilterPicker.chips(
          NotificationFilters.fields(),
          socket.assigns.filters,
          &NotificationFilters.choices/1
        )
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div
      class="preview-shell"
      id="notifications-shell"
      phx-hook="OverviewPanel"
      data-selection={@selection}
      data-panel-heading={
        InvestigationTrail.heading(
          @raw_params,
          if(@investigation_root, do: "notification-heading", else: "notifications-heading"),
          @initial_trail
        )
      }
    >
      <PreviewLayouts.navigation active={:notifications} />
      <main id="main-content" class="preview-main" tabindex="-1">
        <section :if={!@full_page} class="preview-list" aria-labelledby="notifications-heading">
          <header class="preview-heading">
            <h1 id="notifications-heading" class="pf-v6-c-title pf-m-2xl">Notifications</h1><span class="pf-v6-c-badge pf-m-read">{@snapshot[
              "notification_backlog"
            ]["total"] || 0} outstanding</span>
          </header>
          <.link navigate="/notifications/decisions" class="pf-v6-c-button pf-m-link">Routing decisions and reminders</.link>
          <p :if={@snapshot["delivery_enabled"] == false} id="notification-delivery-off">
            Notification delivery is off for this installation.
          </p>
          <p :if={@capacity.degraded} class="preview-caption" id="notification-capacity-warning">
            Immediate and Routine notifications share one transaction slot. Increase the controller database pool to restore reserved capacity.
          </p>
          <div :if={@routing_health} id="notification-routing-health" class="notification-list-note">
            <strong>Recipient routing active</strong>
            <span :if={@routing_health.count > 0 || @routing_health.status == "unavailable"}>
              · {@routing_health.count} {if @routing_health.count == 1,
                do: "routing issue",
                else: "routing issues"} · Operator notice {@routing_health.status}
            </span>
            <p :if={@routing_health.admission_timeouts} id="notification-admission-timeouts">
              Routine batching timed out or was cancelled at least three times in five minutes.
              Messages may arrive individually. Check controller load and database latency.
            </p>
          </div>
          <MondekWeb.DestinationTests.panel
            :if={@panel}
            panel={@panel}
            testing={@testing}
            confirming={@confirming}
            feedback={@test_feedback}
            enabled={@snapshot["delivery_enabled"]}
          />
          <.flapping_settings policy={@policy} draft={@policy_draft} feedback={@policy_feedback} />
          <div class="notification-matching-count preview-caption">
            {@page["total"]} matching notifications
          </div>
          <p class="notification-list-note">
            {ordering(@filters)} Receiver acceptance confirms transport; it does not prove a person read the message.
          </p>
          <div class="notification-filter-toolbar">
            <PreviewFilters.filter_picker
              picker={@filter_picker}
              chips={@chips}
              fields={@fields}
              search={@filters["search"]}
              remove={
                fn field ->
                  NotificationNavigation.path(
                    @filters
                    |> Map.put(field, if(field == "notification_status", do: "all", else: ""))
                    |> Map.delete("notification_page")
                  )
                end
              }
              clear_search={
                NotificationNavigation.path(
                  @filters
                  |> Map.delete("search")
                  |> Map.delete("notification_page")
                )
              }
              form_label="Filter notifications"
              label="Search notifications"
              placeholder="Search or filter notifications"
            />
          </div>
          <section class="preview-table-group" aria-label="Notification delivery list">
            <p :if={@snapshot["occurrences"] == []} id="notification-empty" class="preview-empty">
              No notifications match these filters.
            </p>
            <table
              :if={@snapshot["occurrences"] != []}
              class="pf-v6-c-table pf-m-compact preview-table notification-table"
              aria-label="Notifications"
            >
              <thead class="pf-v6-c-table__thead">
                <tr>
                  <th class="pf-v6-c-table__th" scope="col">Status</th><th
                    class="pf-v6-c-table__th"
                    scope="col"
                  >
                    Notification
                  </th><th class="pf-v6-c-table__th" scope="col">Event</th><th
                    class="pf-v6-c-table__th"
                    scope="col"
                  >
                    Channel
                  </th><th class="pf-v6-c-table__th" scope="col">Attempts</th><th
                    class="pf-v6-c-table__th"
                    scope="col"
                  >
                    Created
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr
                  :for={notice <- @snapshot["occurrences"]}
                  id={"notification-row-" <> notice["id"]}
                  data-overview-row
                >
                  <td class="pf-v6-c-table__td" data-label="Status">
                    <NotificationDetail.status value={notice["status"]} /><span
                      :if={notice["waiting_on_gates"]}
                      class="preview-caption notification-secondary"
                    >{MondekWeb.NotificationComponents.notification_gate_summary(notice)}</span>
                  </td>
                  <td class="pf-v6-c-table__td" data-label="Notification">
                    <.link
                      patch={open_path(@host, notice["id"])}
                      class="preview-result-link"
                      data-overview-open
                    >{NotificationDetail.title(notice)}</.link><span class="preview-caption notification-secondary">{if notice[
                                                                                                                          "monitoring_incident_id"
                                                                                                                        ],
                                                                                                                        do:
                                                                                                                          "Monitoring loss",
                                                                                                                        else:
                                                                                                                          "Health incident"}<span :if={
                      get_in(notice, ["payload", "environment"])
                    }> · {get_in(notice, ["payload", "environment"])}</span></span>
                    <MondekWeb.DeliveryEvidence.summaries events={notice["delivery_events"]} />
                  </td>
                  <td class="pf-v6-c-table__td" data-label="Event">
                    {NotificationDetail.event(notice["kind"])}
                    <span
                      :if={get_in(notice, ["payload", "flapping"])}
                      class="preview-caption notification-secondary"
                    >
                      {flapping_label(notice)}
                    </span>
                  </td>
                  <td class="pf-v6-c-table__td" data-label="Channel">
                    {if String.starts_with?(notice["destination"] || "", "mailto:"),
                      do: "Email",
                      else: "Webhook"}
                    <span
                      :if={notice["destination_id"]}
                      class="preview-caption notification-secondary"
                      data-receiver-id
                    >{notice["destination_id"]}</span>
                  </td>
                  <td class="pf-v6-c-table__td" data-label="Attempts">
                    {notice["attempt_count"] || 0}
                  </td>
                  <td class="pf-v6-c-table__td" data-label="Created">
                    <time
                      datetime={notice["inserted_at"]}
                      title={MondekWeb.EvidencePresentation.time(notice["inserted_at"])}
                    >{MondekWeb.EvidencePresentation.age(notice["inserted_at"], @now)}</time>
                  </td>
                </tr>
              </tbody>
            </table>
            <MondekWeb.PreviewPagination.pagination
              page={@page["page"]}
              size={@page["page_size"]}
              total={@page["total"]}
              label="Notification pages"
              url={
                fn page ->
                  NotificationNavigation.path(Map.put(@filters, "notification_page", page))
                end
              }
            />
          </section>
        </section>
        <section :if={@invalid_identity} class="preview-list">
          <header class="preview-heading">
            <h1 class="pf-v6-c-title pf-m-2xl">Notification not found</h1>
          </header><p class="preview-empty">This notification is not in retained history.</p>
        </section>
        <.live_component
          module={InvestigationStack}
          id="investigation-stack"
          host={@host}
          params={@raw_params}
          now={@now}
          root={@investigation_root}
          initial={@initial_trail}
          context="notifications"
          back={@back}
        />
        <div class="preview-connection" role="status">
          Connection interrupted. Displayed evidence may be out of date. Reconnecting…
        </div>
      </main>
    </div>
    """
  end

  defp flapping_label(%{"status" => "suppressed"}), do: "Suppressed while flapping"

  defp flapping_label(%{"payload" => %{"flapping" => %{"event" => "started"}}}),
    do: "Flapping detected"

  defp flapping_label(%{"payload" => %{"flapping" => %{"event" => "ended"}}}),
    do: "Flapping ended"

  defp flapping_label(_), do: "Flapping"

  defp flapping_settings(assigns) do
    {_, label, _} = List.keyfind(@policies, assigns.policy.mode, 0)
    assigns = assign(assigns, options: @policies, label: label)

    ~H"""
    <details
      id="flapping-policy"
      class="notification-disclosure"
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
    >
      <summary>Flapping settings · {@label}</summary>
      <form id="flapping-form" phx-change="edit_flapping" phx-submit="save_flapping">
        <input type="hidden" name="revision" value={@policy.revision} />
        <fieldset>
          <legend>
            Individual result notifications across this installation.
            Shared conditions and monitoring loss keep their own rules.
          </legend>
          <label :for={{mode, title, explanation} <- @options}>
            <input type="radio" name="mode" value={mode} checked={mode == (@draft || @policy.mode)} />
            <span><strong>{title}</strong>{explanation}</span>
          </label>
        </fieldset>
        <button class="pf-v6-c-button pf-m-primary" phx-disable-with="Saving…">
          Save flapping settings
        </button>
        <p :if={@feedback} role="status">{@feedback}</p>
      </form>
    </details>
    """
  end

  defp ordering(%{"notification_status" => status})
       when status in ~w(all delivered suppressed superseded expired),
       do: "Newest first."

  defp ordering(_), do: "Exhausted retries first, then retrying and queued work. Oldest first."

  defp open_path(host, id) do
    trail = InvestigationTrail.resolve(URI.decode_query(URI.parse(host).query || ""))

    case InvestigationTrail.open(trail, {"notification", id}) do
      {:ok, next} ->
        InvestigationTrail.path(
          host,
          if(List.last(trail) == {"notification", id}, do: Enum.drop(trail, -1), else: next)
        )

      _ ->
        host
    end
  end
end
