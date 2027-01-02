# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.NotificationComponents do
  @moduledoc "Shared delivery evidence for notification and incident pages; no LiveView state."
  import MondekWeb.EvidencePresentation

  def notification_focus(occurrences),
    do:
      Enum.find(
        occurrences,
        &(Mondek.NotificationFilters.outstanding_expiry?(&1) or
            &1["status"] not in ["delivered", "superseded", "suppressed", "expired"])
      ) ||
        List.first(occurrences)

  def notification_explanation(%{
        "status" => "suppressed",
        "suppression" => %{"reason" => "recovery"}
      }),
      do:
        "Suppressed while this result was flapping. The recovery was recorded without sending another alert."

  def notification_explanation(%{"status" => "suppressed"}),
    do:
      "Suppressed while this result was flapping. The receiver already accepted an alert covering this severity and its impacts."

  def notification_explanation(%{"status" => "delivered"}),
    do: "The receiver accepted this notification. This does not mean a person read it."

  def notification_explanation(%{"status" => "superseded"}),
    do:
      "This notification is no longer needed because the incident or its severity changed. It will not be retried."

  def notification_explanation(%{"status" => "expired"}),
    do:
      "The original destination was unavailable past the delivery deadline. Delivery ended without redirecting the notification."

  def notification_explanation(%{"status" => "exhausted"}),
    do:
      "Automatic delivery attempts have stopped. Inspect the receiver failure; restoring the receiver alone will not restart this notification."

  def notification_explanation(%{"status" => "retrying"}),
    do:
      "Delivery was rejected or its outcome is uncertain. The same notification will be retried when eligible."

  def notification_explanation(%{"status" => "delivering"}),
    do: "A delivery attempt is in progress. Receiver acceptance is not yet confirmed."

  def notification_explanation(%{"attempt_count" => count}) when count > 0,
    do:
      "This notification is waiting for another eligible delivery attempt. Its earlier attempts remain in the history."

  def notification_explanation(_),
    do: "This notification is waiting for its first eligible delivery attempt."

  def attempt_result(attempt) do
    [
      badge_text(attempt["status"]),
      attempt_response(attempt),
      attempt["routine_summary"] && "Routine summary"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp attempt_response(%{"http_status" => status}) when is_integer(status), do: "HTTP #{status}"
  defp attempt_response(%{"status" => "accepted", "smtp" => true}), do: "SMTP relay accepted"
  defp attempt_response(%{"status" => "accepted"}), do: nil
  defp attempt_response(attempt), do: attempt["error"] || "No receiver response yet"

  def retry_time(value, now) do
    if active_gate?(value, now),
      do: time(value),
      else: "Scheduled for #{time(value)}; eligible now"
  end

  def notification_check_label(%{"monitoring_incident_id" => id} = occurrence)
      when is_binary(id),
      do: occurrence["check_label"] || "Monitoring loss"

  def notification_check_label(%{"condition_incident_id" => id} = occurrence) when is_binary(id),
    do:
      occurrence["check_label"] || get_in(occurrence, ["payload", "condition", "label"]) ||
        "Shared condition"

  def notification_check_label(occurrence) do
    [
      label(%{"id" => occurrence["assignment_id"], "label" => occurrence["check_label"]}),
      get_in(occurrence, ["payload", "result_key"]),
      if(get_in(occurrence, ["payload", "target"]),
        do: target_label(occurrence["payload"]["target"])
      )
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.join(" · ")
  end

  def requested_scope(occurrence) do
    case get_in(occurrence, ["payload", "requested_fact"]) do
      %{"kind" => "severity", "key" => health} -> badge_text(health) <> " severity"
      %{"kind" => "impact", "label" => label} -> label
      _ -> "Incident ended · " <> humanize(get_in(occurrence, ["payload", "closure_reason"]))
    end
  end

  def notification_gate_summary(%{
        "gates" => ["transport_unavailable"],
        "transport_expires_at" => deadline
      })
      when is_binary(deadline),
      do:
        "The original notification destination is unavailable. Restore its configuration to resume delivery before #{acknowledgement_time(deadline)}."

  def notification_gate_summary(%{"gates" => ["transport_unavailable"]}),
    do:
      "The original notification destination is unavailable. Restore its configuration to resume delivery."

  def notification_gate_summary(%{"case_coverage" => proof} = o) do
    recipient =
      if proof["recipient"] == "native",
        do: o["destination_id"] || "this destination",
        else: proof["recipient"]

    "Parent notification #{proof["occurrence"]} was accepted for #{recipient}. Recheck by #{acknowledgement_time(proof["until"])}."
  end

  def notification_gate_summary(occurrence) do
    gates = Enum.map_join(occurrence["gates"] || [], " and ", &humanize/1)

    if occurrence["gated_indefinitely"],
      do:
        "Waiting for #{gates}. Acknowledgement has no scheduled expiry and ends with the incident, a higher severity above its limit, a new impact, or an operator ending it.",
      else: "Waiting for #{gates} until #{acknowledgement_time(occurrence["gated_until"])}."
  end
end
