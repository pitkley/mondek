# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBehavior do
  @moduledoc """
  Read-only result investigation. Separate current controls from the outcome of
  a particular frozen notification. Only safe display fields leave this module.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    CaseControls,
    CorrelationReservation,
    Correlations,
    FlappingPolicy,
    Incident,
    Maintenance,
    Monitoring,
    NotificationDelivery,
    NotificationEligibility,
    Observation,
    Occurrence,
    Repo,
    ResultStream
  }

  def for_result(inspection, at) do
    result = inspection["stream"]
    stream = Repo.get!(ResultStream, result["id"])
    open = Repo.get_by(Incident, stream_id: stream.id, status: "open")

    group =
      (open && open.condition_incident_id) ||
        get_in(List.first(inspection["incidents"]) || %{}, ["condition_incident_id"])

    shared = not is_nil(group || stream.condition)
    windows = Maintenance.active_for_rows([Map.put(result, "key", stream.id)], at)[stream.id]
    controls = NotificationEligibility.controls(open, windows, at) ++ case_controls(open, at)
    enabled = NotificationDelivery.enabled?()

    named =
      match?(%{active_ids: [_, _ | _]}, Application.get_env(:mondek, :notification_destinations))

    targets = if enabled or named, do: NotificationDelivery.active_targets(), else: [nil]
    base = if shared, do: "Shared condition", else: "Individual result"

    scope = %{
      stream: stream,
      open: open,
      group: group,
      shared: shared,
      controls: controls,
      enabled: enabled
    }

    recipients =
      for target <- targets do
        key = target && Mondek.NotificationOwnership.key(target)
        label = if length(targets) > 1, do: base <> " · " <> target_label(target), else: base
        recipient(inspection, at, scope, key, label)
      end

    # Recipient-specific lookups can read 100 historical rows each. Only
    # their latest messages need event summaries, often for the same event.
    missing = for %{latest: %{id: id, delivery_events: nil}} <- recipients, do: id
    events = Mondek.NotificationEventInspection.for_occurrences(missing, at, :summary)

    recipients =
      Enum.map(recipients, fn
        %{latest: %{id: id, delivery_events: nil}} = recipient ->
          put_in(recipient, [:latest, :delivery_events], Map.get(events, id, []))

        recipient ->
          recipient
      end)

    %{recipients: recipients}
  end

  defp target_label(target) do
    id =
      get_in(target.payload, ["email", "destination_id"]) ||
        get_in(target.payload, ["webhook_delivery", "destination_id"])

    config = Application.fetch_env!(:mondek, :notification_destinations)
    label = config.destinations[id].label

    if Enum.any?(config.active_ids, &(&1 != id and config.destinations[&1].label == label)),
      do: "#{label} (#{id})",
      else: label
  end

  defp recipient(inspection, at, scope, destination, label) do
    %{
      stream: stream,
      open: open,
      group: group,
      shared: shared,
      controls: controls,
      enabled: enabled
    } = scope

    result = inspection["stream"]

    query =
      case destination do
        nil -> Occurrence
        key -> Mondek.NotificationOwnership.for_recipient(Occurrence, key)
      end

    notices = notices(inspection, group, at, {destination, query})
    latest = List.first(notices)
    # A previous incident's delivery history cannot explain a new open
    # incident that never created delivery work (e.g. delivery was off).
    current =
      if open && !group, do: Enum.find(notices, &(&1["incident_id"] == open.id)), else: latest

    flap =
      if !shared && stream.flapping["active"] && !result["retired"],
        do: flapping(stream, notices, enabled, controls, destination)

    pending = get_in(result, ["qualification", "pending"]) || []
    batch = batch_status(current)

    context = %{
      retired: result["retired"],
      enabled: enabled,
      shared: shared,
      open: open,
      pending: pending,
      controls: controls,
      flap: flap,
      latest: current,
      batch: batch
    }

    {headline, next} = summary(context)

    %{
      label: label,
      headline: headline,
      next: next,
      reasons:
        omitted_history(stream.id) ++
          List.wrap(Mondek.MonitoringLoss.result_acknowledgement(stream.id, at)) ++
          reasons(context, result),
      incident_id:
        group || (open && open.id) ||
          (latest && (latest["condition_incident_id"] || latest["incident_id"])),
      latest: recorded(latest, if(current == latest, do: batch, else: batch_status(latest))),
      accepted: accepted_failure(stream.id, group, query),
      flap: flap
    }
  end

  defp omitted_history(stream_id) do
    case Mondek.FlapHistory.omitted(stream_id) do
      0 ->
        []

      count ->
        caption = Mondek.FlapHistory.caption(count)

        case Application.get_env(:mondek, :notification_destinations) do
          %{active_ids: [_, _ | _]} -> ["Across destinations: " <> caption]
          _ -> [caption]
        end
    end
  end

  # Reuse the inspected rows unless the all-destination page may have
  # hidden earlier work for this address.
  defp individual_notices(inspection, _, nil, _), do: inspection["occurrences"]

  defp individual_notices(inspection, at, key, query) do
    rows = inspection["occurrences"]

    local =
      Enum.filter(rows, fn row ->
        Mondek.NotificationOwnership.key(%{
          destination: row["destination"],
          payload: row["payload"]
        }) == key
      end)

    if length(rows) == 100 and length(local) < 100 do
      ids = Enum.map(inspection["incidents"], & &1["id"])

      Repo.all(
        from o in query,
          where: o.incident_id in ^ids,
          order_by: [desc: o.inserted_at, desc: o.id],
          limit: 100
      )
      |> Monitoring.inspect_occurrences(at, :without_events)
    else
      local
    end
  end

  # Use inspected delivery decisions. Reports in one upload share a receipt
  # time, so compare source sequence before the per-incident revision.
  defp notices(inspection, nil, at, {key, query}) do
    notices = individual_notices(inspection, at, key, query)
    seq = Map.new(inspection["evidence"], &{&1["id"], &1["sequence"]})

    missing =
      notices
      |> Enum.map(&get_in(&1, ["payload", "observation_id"]))
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(seq, &1)))

    seq =
      if missing == [] do
        seq
      else
        earlier =
          Repo.all(from o in Observation, where: o.id in ^missing, select: {o.id, o.sequence})

        Map.merge(seq, Map.new(earlier))
      end

    Enum.sort_by(
      notices,
      fn o ->
        {o["inserted_at"], Map.get(seq, o["payload"]["observation_id"], 0),
         o["attention_revision"]}
      end,
      :desc
    )
  end

  defp notices(_, group, at, {_, query}) do
    Repo.all(
      from o in query,
        where: o.condition_incident_id == ^group,
        order_by: [desc: o.inserted_at, desc: o.attention_revision, desc: o.id],
        limit: 1
    )
    |> Monitoring.inspect_occurrences(at, :without_events)
  end

  defp case_controls(nil, _), do: []

  defp case_controls(open, at) do
    with %{"case_id" => id} <- Correlations.membership("individual", open.id),
         %{active: true, until: until} <- CaseControls.data(id, at) do
      [{"case_acknowledgement", until}]
    else
      _ -> []
    end
  end

  defp batch_status(nil), do: nil

  defp batch_status(o) do
    Repo.one(
      from r in CorrelationReservation,
        where:
          r.occurrence_id == ^o["id"] and
            r.status in ["reserved", "accepted"],
        select: r.status,
        limit: 1
    )
  end

  defp accepted_failure(stream_id, group, query) do
    scope =
      if group,
        do: dynamic([o], o.condition_incident_id == ^group),
        else:
          dynamic(
            [o],
            o.incident_id in subquery(
              from i in Incident, where: i.stream_id == ^stream_id, select: i.id
            )
          )

    Repo.one(
      from o in query,
        join: t in Attempt,
        on: t.occurrence_id == o.id,
        where: ^scope,
        where: t.status == "accepted" and o.kind != "resolved",
        where: fragment("?->'requested_fact'->>'kind' IS DISTINCT FROM 'impact'", o.payload),
        where:
          fragment(
            "COALESCE(?->'flapping'->>'health', ?->>'health', ?->>'group_health_at_creation') IN ('WARN','CRIT')",
            o.payload,
            o.payload,
            o.payload
          ),
        order_by: [desc: t.finished_at, desc: t.id],
        limit: 1,
        select: {o.id, o.payload, t.finished_at}
    )
    |> case do
      nil ->
        nil

      {id, payload, time} ->
        %{
          id: id,
          at: Monitoring.iso(time),
          health:
            case payload["requested_fact"] do
              %{"kind" => "severity", "key" => severity} -> severity
              _ -> payload["health"] || payload["group_health_at_creation"]
            end
        }
    end
  end

  defp flapping(stream, notices, enabled, controls, destination) do
    episode = stream.flapping["episode_id"]
    state = if stream.flap_delivery["episode_id"] == episode, do: stream.flap_delivery, else: %{}
    coverage = Mondek.FlapDelivery.coverage(state, destination)
    mode = FlappingPolicy.mode()

    covered =
      mode == "suppress_repeats" and is_nil(coverage["pending_start"]) and
        NotificationEligibility.repeat?(coverage, "CRIT", [])

    critical =
      cond do
        !enabled ->
          "Delivery is off."

        covered ->
          "Another Critical with no new impact is suppressed."

        controls != [] ->
          "Flapping allows a qualified Critical. Active controls may still hold delivery."

        true ->
          "Flapping allows a new qualified Critical alert."
      end

    suppressed =
      Enum.find(
        notices,
        &(&1["status"] == "suppressed" and
            get_in(&1, ["suppression", "episode_id"]) == episode)
      )

    %{
      mode: mode,
      since: stream.flapping["since"],
      highest: if(!coverage["pending_start"], do: coverage["highest"]),
      suppressed: coverage["suppressed"] || 0,
      critical: critical,
      suppressed_id: suppressed && suppressed["id"]
    }
  end

  defp recorded(nil, _), do: nil

  defp recorded(o, batch) do
    reason =
      case {batch, get_in(o, ["suppression", "reason"])} do
        {"accepted", _} -> "The receiver accepted this alert in a case batch."
        {"reserved", _} -> "Reserved for a case batch."
        {_, "recovery"} -> "Recovery suppressed while flapping."
        {_, "repeat_failure"} -> "Repeated failure suppressed while flapping."
        _ -> nil
      end

    %{
      id: o["id"],
      at: o["inserted_at"],
      status: o["status"],
      reason: reason,
      delivery_events: o["delivery_events"]
    }
  end

  defp time(value) when is_binary(value), do: time(Monitoring.parse!(value))
  defp time(value), do: Calendar.strftime(value, "%d %b %Y, %H:%M:%S UTC")

  defp shared_hold(%{"gates" => [_ | _] = gates} = notice) do
    reason =
      Enum.map_join(gates, " and ", fn
        "acknowledgement" -> "shared acknowledgement"
        "individual_acknowledgement" -> "contributor acknowledgement"
        "warning_evidence" -> "a contributor reporting Warning"
        "higher_severity_delivery" -> "higher severity delivery"
        "maintenance" -> "maintenance"
        "case_coverage" -> "parent notification coverage"
        "case_acknowledgement" -> "case acknowledgement"
        "exact_batch_delivery" -> "case delivery"
        "transport_unavailable" -> "the original notification destination to be restored"
      end)

    deadline =
      cond do
        Enum.any?(
          gates,
          &(&1 in ["exact_batch_delivery", "higher_severity_delivery", "transport_unavailable"])
        ) ->
          ". Delivery will be rechecked"

        notice["gated_until"] ->
          " until #{time(notice["gated_until"])}"

        true ->
          " with no scheduled expiry"
      end

    "The recorded shared alert is waiting for #{reason}#{deadline}."
  end

  defp shared_hold(_), do: nil

  defp reasons(c, result) do
    pending =
      for p <- c.pending do
        "#{severity(p["health"])} needs #{result["qualification"]["duration_seconds"]} seconds of sustained evidence from #{time(p["started_at"])}."
      end

    controls =
      Enum.map(c.controls, fn {name, until} ->
        label =
          case name do
            "acknowledgement" -> "Acknowledgement"
            "case_acknowledgement" -> "Case acknowledgement"
            "maintenance" -> "Maintenance"
          end

        if until,
          do: "#{label} is active until #{time(until)}.",
          else: "#{label} has no scheduled expiry."
      end)

    other = [
      if(c.shared,
        do:
          "Shared alerts depend on all supporting results. Flapping on this result cannot suppress them."
      ),
      if(Incident.provisional_recovery?(c.open),
        do:
          "The last qualified measurement was healthy. After flapping, the incident stays open until stability is confirmed."
      ),
      if(!c.open and c.pending != [], do: "No incident has qualified yet."),
      if(c.latest && c.latest["status"] == "exhausted",
        do: "Automatic retries for the recorded notification have stopped."
      ),
      if(c.shared, do: shared_hold(c.latest)),
      if(!c.shared && c.latest && c.latest["case_coverage"],
        do:
          "The parent notification was accepted for this destination. Recheck by #{time(c.latest["gated_until"])}."
      ),
      if(
        c.latest && c.latest["kind"] == "resolved" &&
          c.latest["status"] in ["pending", "retrying"] && c.controls != [],
        do: "Failure holds do not delay this incident closure notice."
      ),
      if(c.latest && c.latest["status"] == "retrying" && c.latest["next_retry_at"],
        do: "Next eligible retry at #{time(c.latest["next_retry_at"])}."
      ),
      if(c.flap && c.flap.mode == "suppress_repeats" && c.flap.highest,
        do: "Repeats through #{severity(c.flap.highest)} are covered unless a new impact appears."
      )
    ]

    pending ++ controls ++ Enum.reject(other, &is_nil/1)
  end

  defp severity("WARN"), do: "Warning"
  defp severity("CRIT"), do: "Critical"

  defp summary(%{retired: true}),
    do: {"Result retired", "No new measurements are expected for this result."}

  defp summary(%{enabled: false}),
    do: {"Delivery is off", "New notifications are disabled for this installation."}

  defp summary(%{shared: true, latest: nil}),
    do:
      {"Shared notification policy",
       "No shared notification is recorded for the current destination."}

  defp summary(%{shared: true}),
    do:
      {"Shared notification policy",
       "Review the shared incident for individual contributors and controls."}

  defp summary(%{pending: [_ | _]}),
    do: {"Waiting for qualification", "Fresh measurements must confirm the pending severity."}

  defp summary(%{latest: %{"status" => "delivering"}}),
    do: {"Delivery in progress", "New controls cannot recall an attempt already underway."}

  defp summary(%{latest: %{"waiting_on_gates" => true}, batch: nil}),
    do:
      {"Failure delivery on hold",
       "All applicable controls must clear before a held alert can be sent."}

  defp summary(%{batch: "accepted"}),
    do: {"Accepted in a case batch", "This receipt covers only the facts in that delivery."}

  defp summary(%{batch: "reserved"}),
    do: {"Waiting for case delivery", "The original alert remains available for fallback."}

  defp summary(%{latest: %{"status" => "expired"}}),
    do:
      {"Delivery expired",
       "The original notification destination was unavailable past its deadline."}

  defp summary(%{latest: %{"status" => "exhausted"}}),
    do: {"Delivery attempts exhausted", "Review the delivery history before requesting a retry."}

  defp summary(%{latest: %{"status" => "pending"}}),
    do: {"Notification queued", "Receiver acceptance has not been confirmed."}

  defp summary(%{latest: %{"status" => "retrying"}}),
    do: {"Retry pending", "Receiver acceptance has not been confirmed."}

  defp summary(%{flap: %{mode: "suppress_repeats", highest: h}}) when h in ["WARN", "CRIT"],
    do:
      {"Repeated notifications suppressed",
       "Stabilization can trigger a notice even if the result remains unhealthy."}

  defp summary(%{open: nil, flap: %{mode: "suppress_repeats"}}),
    do:
      {"No open incident",
       "No failure severity is covered yet. A qualified failure can still alert."}

  defp summary(%{open: nil}),
    do: {"No open incident", "A new qualified failure can trigger an alert."}

  defp summary(%{latest: %{"status" => "delivered"}}),
    do:
      {"Receiver accepted the notification",
       "A change in severity or impact can trigger an update."}

  defp summary(_), do: {"Incident open", "No current delivery is pending for this result."}
end
