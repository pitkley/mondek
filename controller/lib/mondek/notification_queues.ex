# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationQueues do
  @moduledoc """
  Keep the active receiver's four slots independent of historical deliveries
  and blocked retries. Case reconciliation has its own slot so blocked work
  cannot queue ahead of it. Queue names never contain receiver input.
  """
  import Ecto.Query
  alias Mondek.{CorrelationBatch, NotificationDelivery, Occurrence, Repo}

  @workers ["Mondek.NotificationWorker", "Mondek.CorrelationDeliveryWorker"]
  @waiting ~w(available scheduled retryable)

  def child_spec(_),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}, restart: :temporary}

  def start_link(_) do
    reassign()
    :ignore
  end

  def queue(%{"case_id" => _}), do: :notification_cases
  def queue(%{"batch_id" => id}), do: lookup(CorrelationBatch, id)
  def queue(%{"occurrence_id" => id}), do: lookup(Occurrence, id)

  defp lookup(schema, id), do: Map.get(assignments(schema, [id]), id, :notification_control)

  defp assignments(_, []), do: %{}

  defp assignments(schema, ids) do
    Repo.all(
      from n in schema,
        where: n.id in ^ids,
        select:
          {n.id, n.destination, fragment("?->'email'->>'from'", n.payload),
           fragment("?->'webhook_delivery'->>'destination_id'", n.payload),
           fragment("?->'webhook_delivery'->>'destination_hash'", n.payload)}
    )
    |> Map.new(fn {id, destination, sender, name, hash} ->
      payload = %{
        "email" => %{"from" => sender},
        "webhook_delivery" => %{"destination_id" => name, "destination_hash" => hash}
      }

      {id, classify(%{destination: destination, payload: payload})}
    end)
  end

  def classify(notice) do
    cond do
      not NotificationDelivery.enabled?() -> :notification_control
      not NotificationDelivery.available?(notice) -> :notification_control
      active?(notice.destination) -> :notifications
      true -> :notification_legacy
    end
  end

  # Availability already checked the frozen webhook URL fingerprint. Avoid
  # rendering a new snapshot (the endpoint hasn't started during handover).
  defp active?(destination) do
    case Application.get_env(:mondek, :notification_adapter, :webhook) do
      :smtp ->
        destination == "mailto:" <> Application.fetch_env!(:mondek, :smtp)[:to]

      :webhook ->
        case Application.get_env(:mondek, :webhook) do
          nil -> destination == Application.get_env(:mondek, :webhook_url)
          config -> destination == "webhook:" <> config.active
        end
    end
  end

  # Only change queue metadata before Oban starts. Include interrupted
  # case reconciliations so Lifeline rescues them on the dedicated queue.
  # No execution is released early. Delivery workers recheck after rescue.
  defp movable do
    from j in Oban.Job,
      where:
        j.worker in @workers and
          (j.state in @waiting or
             (j.state == "executing" and j.worker == "Mondek.CorrelationDeliveryWorker" and
                not is_nil(fragment("?->>'case_id'", j.args))))
  end

  def reassign(cursor \\ 0) do
    jobs =
      Repo.all(
        from j in movable(),
          where: j.id > ^cursor,
          order_by: j.id,
          limit: 100,
          select: %{id: j.id, args: j.args, queue: j.queue}
      )

    if jobs != [] do
      native = assignments(Occurrence, for(%{args: %{"occurrence_id" => id}} <- jobs, do: id))
      batches = assignments(CorrelationBatch, for(%{args: %{"batch_id" => id}} <- jobs, do: id))

      jobs
      |> Enum.group_by(fn
        %{args: %{"case_id" => _} = args} ->
          Atom.to_string(queue(args))

        %{args: args} ->
          target =
            native[args["occurrence_id"]] || batches[args["batch_id"]] || :notification_control

          Atom.to_string(target)
      end)
      |> Enum.each(fn {target, group} ->
        ids = for job <- group, job.queue != target, do: job.id

        if ids != [] do
          Repo.update_all(from(j in movable(), where: j.id in ^ids),
            set: [queue: target]
          )
        end
      end)

      reassign(List.last(jobs).id)
    else
      :ok
    end
  end

  # Oban acknowledges a snooze against the execution timestamp and restores
  # the attempt count. A stale executor must never move its replacement.
  def dispatch(%Oban.Job{state: "executing", id: id} = job, perform) when is_integer(id) do
    target = Atom.to_string(queue(job.args))

    if target == job.queue do
      perform.()
    else
      Repo.update_all(
        from(j in Oban.Job,
          where: j.id == ^id and j.state == "executing" and j.attempted_at == ^job.attempted_at
        ),
        set: [queue: target]
      )

      {:snooze, 0}
    end
  end

  def dispatch(_job, perform), do: perform.()
end
