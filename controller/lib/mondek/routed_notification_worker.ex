# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RoutedNotificationWorker do
  @moduledoc """
  One job per named obligation or monitoring audience. Resolve successors under the same
  budget. Wait for the admission commit before sending and release the
  transaction permit for the entire network call.
  """
  use Oban.Worker, queue: :notifications, max_attempts: 100
  import Ecto.Query

  alias Mondek.{
    NotificationDelivery,
    NotificationQualification,
    NotificationQueues,
    NotificationTransactions,
    Occurrence,
    Repo
  }

  def job(row), do: new(%{occurrence_id: row.id}, queue: NotificationQueues.classify(row))
  def enqueue!(row), do: Oban.insert!(job(row))

  @impl true
  def timeout(_), do: :timer.minutes(1)

  @impl true
  def perform(job), do: NotificationQueues.dispatch(job, fn -> execute(job) end)

  defp execute(%{args: %{"receipt" => receipt}} = job) do
    finish(job, receipt)
  end

  defp execute(%{args: %{"monitoring_event" => _, "occurrence_id" => id}} = job) do
    row = Repo.get!(Occurrence, id)
    class = NotificationQueues.delivery_class(row)

    case admit_with_retry(class, fn ->
           NotificationQualification.admit_monitoring(job)
         end) do
      {:ok, {:ok, %{encoded: encoded, id: group, member: member}}} ->
        result = NotificationDelivery.deliver_named(encoded)

        finish(job, %{
          "monitoring" => group,
          "class" => Atom.to_string(class),
          "accepted" => accepted?(result),
          "wait" => retry_after(result),
          "message" => member
        })

      {:ok, {:ok, :ended}} ->
        :ok

      {:ok, {:ok, {why, seconds}}} when why in [:held, :wait] ->
        {:snooze, seconds}

      {:ok, {:ok, :blocked}} ->
        {:snooze, 30}

      {:ok, {:ok, :busy}} ->
        {:snooze, 1}

      {:error, _} ->
        {:snooze, 1}

      _ ->
        {:error, :admission_failed}
    end
  end

  defp execute(%{args: %{"occurrence_id" => id}} = job) do
    case Repo.get(Occurrence, id) do
      %Occurrence{status: "delivered"} ->
        :ok

      %Occurrence{projection: %{}} = row ->
        class = NotificationQueues.delivery_class(row)

        peers =
          if job.args["mondek_hold_revision"],
            do: [],
            else: Mondek.NotificationEnvelope.candidates(row)

        case peers do
          [] ->
            direct(job, row, class)

          peers ->
            group(job, row, peers, class)
        end

      _ ->
        :ok
    end
  end

  def group(job, row, peers, class) do
    case NotificationTransactions.transaction(class, fn ->
           with {:ok, envelope} <-
                  NotificationQualification.admit_routed_group([row.id | peers]) do
             Mondek.NotificationEnvelope.bind!(envelope.id, job.id)
             {:ok, envelope}
           end
         end) do
      {:ok, {:ok, envelope}} ->
        result =
          NotificationDelivery.deliver_named(envelope.encoded)

        finish(job, %{
          "group" => envelope.id,
          "class" => "routine",
          "accepted" => accepted?(result),
          "wait" => retry_after(result),
          "message" => row.id
        })

      {:error, :notification_lock_timeout} ->
        {:snooze, 1}

      _ when job.worker == "Mondek.NotificationCaseProbe" ->
        :ok

      _ ->
        direct(job, row, class)
    end
  end

  defp direct(job, row, class) do
    admit = fn ->
      current =
        Repo.one!(
          from o in Occurrence,
            where: o.obligation_id == ^row.obligation_id,
            order_by: [desc: o.message_version],
            limit: 1
        )

      NotificationQualification.admit_routed(current.id, job)
    end

    case admit_with_retry(class, admit) do
      {:ok, {:ok, {message, attempt, bytes}}} ->
        result = NotificationDelivery.deliver_projection(message, bytes)

        receipt = %{
          "attempt" => attempt.id,
          "class" => Atom.to_string(class),
          "accepted" => accepted?(result),
          "wait" => retry_after(result),
          "message" => message.id
        }

        finish(job, receipt)

      {:ok, {:ok, {why, seconds}}} when why in [:held, :wait] ->
        {:snooze, seconds}

      {:ok, {:ok, result}} when result in [:busy, :blocked, :replaced] ->
        {:snooze, if(result == :blocked, do: 30, else: 1)}

      {:ok, {:ok, result}} when result in [:ended, :exhausted, :delivered, :expired] ->
        :ok

      {:error, reason}
      when reason in [
             :notification_lock_timeout,
             :stale_job,
             :stale_notification_config,
             :inactive_route,
             :rollback
           ] ->
        {:snooze, 1}

      _ ->
        {:error, :admission_failed}
    end
  end

  # Sibling pages can briefly contend for an assignment or loss owner.
  # Recompute the entire admission (including monitoring membership) only
  # after rollback and permit release, before any transport or receipt work.
  defp admit_with_retry(class, admit) do
    case NotificationTransactions.transaction(class, admit) do
      {:error, :notification_lock_timeout} when class == :immediate ->
        :telemetry.execute([:mondek, :notification, :immediate_retry], %{count: 1}, %{})
        Process.sleep(2 + :rand.uniform(5))
        NotificationTransactions.transaction(class, admit)

      result ->
        result
    end
  end

  # A receipt timeout must retry recording, never dispatch. Persist only
  # bounded local metadata, never a receiver response or credentials.
  defp finish(job, receipt) do
    class = if receipt["class"] == "immediate", do: :immediate, else: :routine
    status = if receipt["accepted"], do: :accepted, else: :failed

    delay =
      if status == :failed, do: max(receipt["wait"] || 0, backoff_for_message(receipt["message"]))

    case NotificationTransactions.transaction(class, fn ->
           cond do
             receipt["monitoring"] ->
               Mondek.MonitoringDispatch.finish(receipt["monitoring"], status, delay)

             receipt["group"] ->
               with {:ok, :ok} <- NotificationQualification.finish_group(receipt["group"], status) do
                 if status == :failed,
                   do: Mondek.NotificationEnvelope.defer!(receipt["group"], delay)

                 {:ok, :ok}
               end

             true ->
               NotificationQualification.finish(receipt["attempt"], status)
           end
         end) do
      {:ok, {:ok, :ok}} ->
        if status == :accepted do
          :ok
        else
          if job.args["receipt"], do: update_args(job, Map.delete(job.args, "receipt"))
          {:snooze, delay}
        end

      _ ->
        update_args(job, Map.put(job.args, "receipt", receipt))
        {:snooze, 1}
    end
  end

  defp update_args(job, args) do
    {1, _} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.id == ^job.id and j.args == ^job.args and
              fragment("? IS NOT DISTINCT FROM ?", j.attempted_at, ^job.attempted_at)
        ),
        set: [args: args]
      )
  end

  defp accepted?({:ok, :smtp}), do: true
  defp accepted?({:ok, {{_, code, _}, _, _}}), do: code in 200..299
  defp accepted?(_), do: false
  defp retry_after({:error, {:webhook_retry_after, _, seconds}}), do: seconds
  defp retry_after(_), do: nil

  # Snoozes restore the Oban attempt counter. Only actual sends should
  # lengthen the wait, including after a delayed receipt.
  defp backoff_for_message(id) do
    case Repo.get(Mondek.CorrelationCredit, id) do
      nil -> 30
      credit -> min(900, 30 * max(credit.spent, 1))
    end
  end
end
