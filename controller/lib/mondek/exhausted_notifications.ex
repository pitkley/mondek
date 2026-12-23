# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ExhaustedNotifications do
  @moduledoc """
  A reviewed operator decision for one exhausted named delivery. A retry
  replenishes only its own credit epoch. Abandonment ends this version but
  never erases attempts or forgives a future recovery for an opening.
  """
  import Ecto.Query

  alias Mondek.{
    CorrelationCredit,
    CorrelationDelivery,
    Monitoring,
    NotificationPolicy,
    NotificationQualification,
    Occurrence,
    Repo,
    RoutedNotificationWorker
  }

  @salt "notification-exhaustion-v1"

  def review(id, action, actor), do: change(id, action, actor, :review)
  def resolve(id, action, token, actor), do: change(id, action, actor, {:resolve, token})

  defp change(id, action, actor, operation) when action in ~w(retry abandon) do
    NotificationPolicy.validate_actor!(actor)

    NotificationQualification.with_exhausted(id, action, fn row, revision, state ->
      credit =
        Repo.one!(from c in CorrelationCredit, where: c.occurrence_id == ^id, lock: "FOR UPDATE")

      jobs = prior_jobs(row)

      budget =
        if action == "retry",
          do: Application.get_env(:mondek, :notification_max_attempts, 100),
          else: 0

      details = %{
        id: id,
        action: action,
        recipient: row.projection["recipient"],
        destination: row.projection["destination"],
        purpose: row.projection["purpose"],
        epoch: credit.epoch,
        spent: credit.spent,
        new_budget: budget
      }

      claim =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({actor, details, revision, state}, [:deterministic])
        )

      case operation do
        :review ->
          token = Phoenix.Token.sign(MondekWeb.Endpoint, @salt, claim)
          Map.merge(details, %{review_token: token, warning: warning(details)})

        {:resolve, token} ->
          unless is_binary(token) and
                   Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 300) ==
                     {:ok, claim},
                 do: Repo.rollback(:stale_review)

          audit!(details, actor, revision)
          for job <- jobs, do: :ok = Oban.cancel_job(job.id)
          %{id: id, status: settle!(row, action, budget)}
      end
    end)
  end

  defp change(_, _, _, _), do: {:error, :invalid_action}

  defp warning(%{action: "retry"}),
    do: "An earlier attempt may have arrived. Retry with a fresh budget at the same destination."

  defp warning(%{purpose: "closure"}),
    do: "This ends recovery delivery. The receiver may still show an open alert."

  defp warning(_),
    do: "This ends delivery of this message. Earlier attempts may still require a recovery."

  # A job can still refer to the first occurrence after a reviewed version
  # change. Never cancel an executing transport or its unrecorded receipt.
  defp prior_jobs(row) do
    versions =
      from o in Occurrence,
        where: o.obligation_id == ^row.obligation_id,
        select: fragment("?::text", o.id)

    jobs =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.RoutedNotificationWorker" and
              j.state in ~w(available scheduled executing retryable) and
              fragment("?->>'occurrence_id'", j.args) in subquery(versions),
          order_by: j.id,
          lock: "FOR UPDATE"
      )

    if Enum.any?(jobs, &(&1.state == "executing" or Map.has_key?(&1.args, "receipt"))),
      do: Repo.rollback(:delivery_in_progress)

    jobs
  end

  defp audit!(d, actor, revision) do
    Repo.query!(
      """
      INSERT INTO notification_exhaustion_actions
        (occurrence_id,epoch,spent,action,actor,new_budget,policy_revision)
      VALUES ($1,$2,$3,$4,$5,$6,$7)
      """,
      [Ecto.UUID.dump!(d.id), d.epoch, d.spent, d.action, actor, d.new_budget, revision]
    )
  end

  defp settle!(row, "retry", budget) do
    CorrelationDelivery.epoch!(row.id, budget)
    row |> Monitoring.change(%{status: "pending"}) |> RoutedNotificationWorker.enqueue!()
    "pending"
  end

  defp settle!(row, "abandon", _) do
    Monitoring.change(row, %{status: "superseded"})
    "abandoned"
  end
end
