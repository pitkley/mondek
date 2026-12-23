# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationWorker do
  @moduledoc "Durable at-least-once notification delivery; an attempt starts before external I/O."
  use Oban.Worker, queue: :notifications, max_attempts: 100
  import Ecto.Query
  alias Mondek.{NotificationDelivery, NotificationScheduler}
  alias Mondek.{Repo, Monitoring, MonitoringLoss, Conditions, Occurrence, Attempt}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(1)

  @impl Oban.Worker
  def backoff(%Oban.Job{
        attempt: attempt,
        unsaved_error: %{
          reason: %Oban.PerformError{reason: {:error, {:webhook_retry_after, seconds}}}
        }
      }),
      do: max(min(900, 30 * attempt), seconds)

  def backoff(%Oban.Job{args: %{"delivery_channel" => channel}, attempt: attempt})
      when channel in ["smtp", "webhook_http"],
      do: min(900, 30 * attempt)

  def backoff(%Oban.Job{attempt: attempt}), do: min(30, attempt * 2)
  @impl Oban.Worker
  def perform(job), do: Mondek.NotificationQueues.dispatch(job, fn -> execute(job) end)

  defp execute(%Oban.Job{args: %{"occurrence_id" => id}} = job) do
    case begin_attempt(id, nil, job) do
      {:ok, status} when status in [:suppressed, :superseded, :exhausted, :delivered, :expired] ->
        :ok

      {:ok, :delivery_disabled} ->
        {:snooze, 30}

      {:ok, {:gated, seconds}} ->
        {:snooze, seconds}

      {:ok, {occurrence, attempt}} ->
        # Delivery is deliberately outside the database transaction. Crash after this point
        # leaves a visible ambiguous "started" attempt; Oban Lifeline rescues the job.
        result = Mondek.NotificationDelivery.deliver(occurrence)

        finish_attempt(
          occurrence,
          attempt,
          result,
          Monitoring.now(),
          job.attempt >= job.max_attempts
        )

      {:error, :stale_notification_config} ->
        {:snooze, 1}

      {:error, :stale_job} ->
        :ok

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  def begin_attempt(id, at, job \\ nil) do
    Mondek.NotificationTransactions.transaction(fn ->
      Mondek.NotificationActivation.lock!()
      Mondek.Maintenance.lock!(:shared)
      occurrence = Repo.get!(Occurrence, id)
      if occurrence.projection, do: Repo.rollback(:named_admission_required)
      case_id = Mondek.CorrelationDelivery.lock_native!(occurrence)
      context = Monitoring.lock_delivery_context!(occurrence, at)
      occurrence = Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
      # A discarded job from before a manual retry must never use the new
      # epoch. A replaced message still returns its own terminal outcome.
      if job && job.id &&
           occurrence.status not in ["superseded", "delivered", "suppressed", "expired"] do
        current =
          Repo.one(
            from j in Oban.Job,
              where:
                j.id == ^job.id and j.worker == "Mondek.NotificationWorker" and
                  j.state in ["executing", "available", "scheduled", "retryable"] and
                  fragment("?->>'occurrence_id' = ?", j.args, ^id),
              lock: "FOR UPDATE",
              select: j.id
          )

        unless current, do: Repo.rollback(:stale_job)
      end

      # Production dispatch samples the clock after lock waits; tests may inject
      # a controlled instant to exercise exact boundaries.
      at = at || NotificationScheduler.now()

      occurrence =
        if occurrence.transport_expires_at && not NotificationDelivery.expired?(occurrence, at) &&
             NotificationDelivery.available?(occurrence),
           do: Monitoring.change(occurrence, %{transport_expires_at: nil}),
           else: occurrence

      eligibility = Monitoring.delivery_context_eligibility(occurrence, context, at)

      {occurrence, eligibility} =
        cond do
          occurrence.status == "expired" ->
            {occurrence, :expired}

          eligibility in [:delivered, :superseded, :suppressed] ->
            {occurrence, eligibility}

          occurrence.status == "exhausted" ->
            {occurrence, :exhausted}

          NotificationDelivery.expired?(occurrence, at) ->
            {occurrence, :expired}

          not Mondek.NotificationDelivery.enabled?() ->
            {occurrence, :delivery_disabled}

          not is_nil(occurrence.transport_expires_at) ->
            {occurrence, transport_hold(occurrence, at)}

          match?({:replace, _}, eligibility) ->
            {:replace, evidence} = eligibility
            Mondek.CorrelationDelivery.release_pending!(occurrence.id)

            case Mondek.CorrelationDelivery.inspect_gate(occurrence, at) do
              :eligible ->
                next =
                  case context.kind do
                    :condition ->
                      Conditions.replace_message!(occurrence, context.incident, evidence, at)

                    :monitoring ->
                      MonitoringLoss.replace_message!(occurrence, context.incident, evidence, at)
                  end

                {next, Mondek.CorrelationDelivery.gate!(next, case_id, at)}

              gate ->
                {occurrence, gate}
            end

          eligibility == :eligible ->
            {occurrence, Mondek.CorrelationDelivery.gate!(occurrence, case_id, at)}

          true ->
            {occurrence, eligibility}
        end

      id = occurrence.id
      job = if job, do: %{job | args: Map.put(job.args, "occurrence_id", id)}

      {occurrence, eligibility} =
        if eligibility == :eligible and not NotificationDelivery.available?(occurrence) do
          blocked =
            Monitoring.change(occurrence, %{
              transport_expires_at: NotificationDelivery.transport_deadline(at)
            })

          {blocked, transport_hold(blocked, at)}
        else
          {occurrence, eligibility}
        end

      {eligibility, payload} =
        if eligibility == :eligible do
          case Mondek.NotificationLegacyAdmission.payload(occurrence) do
            {:ok, payload} -> {:eligible, payload}
            :blocked -> {{:gated, ["legacy_disclosure"], DateTime.add(at, 30)}, nil}
          end
        else
          {eligibility, nil}
        end

      {reasons, due} =
        case eligibility do
          {:gated, gates, until} -> {gates, until}
          :delivery_disabled -> {["delivery_disabled"], DateTime.add(at, 30)}
          _ -> {nil, nil}
        end

      if job && job.id do
        # Oban overwrites meta during snooze. Fence the wake against the
        # exact revision and message even if an edit races the snooze commit.
        args =
          if reasons,
            do: Map.put(job.args, "mondek_hold_revision", occurrence.gate_revision),
            else: Map.delete(job.args, "mondek_hold_revision")

        Repo.update_all(
          from(j in Oban.Job,
            where: j.id == ^job.id and fragment("?->>'occurrence_id' = ?", j.args, ^id)
          ),
          set: [args: args]
        )
      end

      NotificationScheduler.record!(occurrence, job, at, reasons, due, eligibility == :eligible)

      case eligibility do
        :expired ->
          Monitoring.change(occurrence, %{status: "expired"})
          :expired

        :exhausted ->
          :exhausted

        :delivered ->
          :delivered

        :suppressed ->
          :suppressed

        :superseded ->
          Monitoring.change(occurrence, %{status: "superseded"})
          :superseded

        :delivery_disabled ->
          :delivery_disabled

        {:gated, _gates, until} ->
          seconds =
            if until,
              do: max(1, div(DateTime.diff(until, at, :microsecond) + 999_999, 1_000_000)),
              else: 86_400

          {:gated, min(86_400, seconds)}

        :eligible ->
          case Mondek.CorrelationDelivery.spend_native!(occurrence) do
            :exhausted ->
              Monitoring.change(occurrence, %{status: "exhausted"})
              :exhausted

            :ok ->
              attempt =
                Repo.insert!(%Attempt{occurrence_id: id, status: "started", started_at: at})

              occurrence = Monitoring.change(occurrence, %{status: "delivering"})
              {%{occurrence | payload: payload}, attempt}
          end
      end
    end)
  end

  defp transport_hold(notice, at) do
    due = Enum.min([notice.transport_expires_at, DateTime.add(at, 30)], DateTime)
    {:gated, ["transport_unavailable"], due}
  end

  defp finish_attempt(occurrence, attempt, result, at, exhausted?) do
    {success?, status, error} =
      case result do
        {:ok, :smtp} ->
          {true, nil, nil}

        {:ok, {{_, code, _}, _, _}} when code in 200..299 ->
          {true, code, nil}

        {:ok, {{_, code, _}, _, _}} ->
          {false, code, "Receiver rejected delivery"}

        {:error, {:webhook_retry_after, code, _}} ->
          {false, code, "Webhook receiver requested a later retry"}

        {:error, reason} ->
          {false, nil, failure_message(reason)}
      end

    Mondek.NotificationTransactions.transaction(fn ->
      # Individual delivery locks its assignment; grouped delivery locks the
      # condition identity and never takes another observer's assignment lock.
      Mondek.CorrelationDelivery.lock_native!(occurrence)
      # After I/O the admitting controller may have been superseded. Record
      # the receipt without running a loss sweep under its old settings.
      context =
        if id = occurrence.monitoring_incident_id do
          MonitoringLoss.lock_incident!(id)
          %{kind: :monitoring}
        else
          Monitoring.lock_delivery_context!(occurrence, at)
        end

      current = Repo.one!(from o in Occurrence, where: o.id == ^occurrence.id, lock: "FOR UPDATE")

      Monitoring.change(attempt, %{
        status: if(success?, do: "accepted", else: "failed_or_ambiguous"),
        http_status: status,
        error: error,
        finished_at: at
      })

      # A rescued execution may finish after a newer attempt was accepted.
      # Retain each attempt's result without erasing known delivery or its time.
      unless current.status in ["superseded", "delivered", "suppressed", "expired"],
        do:
          Monitoring.change(current, %{
            status:
              cond do
                success? -> "delivered"
                exhausted? or result == {:error, :webhook_template_failed} -> "exhausted"
                true -> "retrying"
              end,
            delivered_at: if(success?, do: at, else: nil)
          })

      if success?, do: Mondek.FlapDelivery.accepted!(current)

      if context.kind == :condition do
        if success?, do: Conditions.delivery_accepted!(current, at)
        Conditions.request_gate_wake!(context.incident.id)
      end
    end)

    Monitoring.notify()

    case result do
      {:error, :webhook_template_failed} -> {:discard, failure_message(:webhook_template_failed)}
      {:error, {:webhook_retry_after, _, seconds}} -> {:error, {:webhook_retry_after, seconds}}
      _ -> if success?, do: :ok, else: {:error, error}
    end
  end

  defp failure_message(:smtp_authentication_rejected), do: "SMTP authentication was rejected"

  defp failure_message(:smtp_authentication_unavailable),
    do: "SMTP relay does not offer the required authentication"

  defp failure_message(:smtp_tls_required),
    do: "SMTP relay does not offer the required TLS encryption"

  defp failure_message(:smtp_tls_rejected),
    do: "SMTP TLS negotiation or certificate verification failed"

  defp failure_message(:smtp_connection_refused), do: "SMTP connection was refused"

  defp failure_message(:smtp_timeout_or_ambiguous),
    do: "SMTP attempt timed out; relay acceptance is uncertain"

  defp failure_message(:smtp_configuration_unavailable),
    do: "SMTP configuration is unavailable for this queued notification"

  defp failure_message(:smtp_rejected_or_unavailable),
    do: "SMTP relay rejected delivery or the connection failed; acceptance may be uncertain"

  defp failure_message(:webhook_template_failed),
    do:
      "Webhook template could not render this notification; fix the template for future notifications"

  defp failure_message(:webhook_configuration_unavailable),
    do: "Original webhook destination configuration is unavailable; restore its ID and URL"

  defp failure_message(:webhook_transport_failed),
    do: "Webhook connection, TLS verification or request failed; acceptance may be uncertain"

  defp failure_message(:webhook_timeout_or_ambiguous),
    do: "Webhook attempt timed out; receiver acceptance is uncertain"

  defp failure_message(reason), do: inspect(reason, limit: 20, printable_limit: 300)
end
