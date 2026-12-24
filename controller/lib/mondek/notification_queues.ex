# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationQueues do
  @moduledoc """
  Keep the active receiver's four slots independent of historical deliveries
  and blocked retries. Case reconciliation has its own slot so blocked work
  cannot queue ahead of it. Queue names never contain receiver input.
  """
  use GenServer
  import Ecto.Query

  alias Mondek.{
    CorrelationBatch,
    NotificationCapacity,
    NotificationActivation,
    NotificationDelivery,
    Occurrence,
    Repo
  }

  def start_link(_) do
    if Oban.config().queues == [] do
      :ignore
    else
      GenServer.start_link(__MODULE__, nil, name: __MODULE__)
    end
  end

  @impl true
  def init(_) do
    :ok = Oban.Notifier.listen(Oban, :mondek_activation)
    {:ok, nil, 1000}
  end

  # A missed notification or restarted producer must not leave a stale
  # controller competing for work. Pausing lets admitted sends finish.
  @impl true
  def handle_info({:notification, :mondek_activation, _}, state), do: handle_info(:timeout, state)

  def handle_info(:timeout, state) do
    case Application.get_env(:mondek, :notification_generation) do
      {generation, _} when generation > 0 ->
        case NotificationActivation.readiness() do
          {:error, :stale_notification_config} ->
            if Enum.any?(Oban.check_all_queues(), &(not &1.paused)),
              do: Oban.pause_all_queues(local_only: true)

          :ok ->
            NotificationCapacity.reconcile()

          _ ->
            :ok
        end

      _ ->
        :ok
    end

    {:noreply, state, 1000}
  end

  @workers [
    "Mondek.NotificationBurstWorker",
    "Mondek.NotificationCaseProbe",
    "Mondek.RoutedNotificationWorker",
    "Mondek.NotificationWorker",
    "Mondek.CorrelationDeliveryWorker"
  ]
  @waiting ~w(available scheduled retryable)

  # A configuration lists at most 16 IDs including the first active destination.
  # Allocate atoms only at compile time. Rebuild the assignment on startup
  # before admitting delivery, then check it again on every execution.
  @drains for n <- 1..15, do: :"notification_drain_#{n}"
  @immediates for n <- 1..16, do: :"notification_immediate_#{n}"
  @drain_names Enum.map(@drains ++ @immediates, &Atom.to_string/1)

  def oban_options(opts) do
    case {opts[:queues], Application.get_env(:mondek, :notification_destinations)} do
      {queues, config} when is_list(queues) and not is_nil(config) ->
        # A retired destination can be owed a closure even when no delivery
        # is queued at boot. Keep its producer ready for that later work.
        drains = for {_, queue} <- slots(config), do: {queue, 2}
        pages = for {_, {_, page}} <- producers(config), do: {page, 1}
        queues = Keyword.delete(queues, :notification_legacy)

        queues =
          case config do
            %{active_ids: [_, _ | _]} -> Keyword.put(queues, :notifications, 2)
            _ -> queues
          end

        Keyword.put(opts, :queues, queues ++ drains ++ pages ++ [notification_collection: 2])

      _ ->
        opts
    end
  end

  def producers(:invalid), do: %{}

  def producers(file) do
    drains = slots(file)

    file.destinations
    |> Map.keys()
    |> Enum.sort()
    |> Enum.zip(@immediates)
    |> Map.new(fn {id, page} -> {id, {Map.get(drains, id, :notifications), page}} end)
  end

  def delivery_class(%{projection: %{"delivery_class" => "immediate"}}), do: :immediate
  def delivery_class(_), do: :routine

  defp slots(:invalid), do: %{}

  defp slots(%{active: active, destinations: destinations}) do
    destinations
    |> Map.delete(active)
    |> Map.keys()
    |> Enum.sort()
    |> Enum.zip(@drains)
    |> Map.new()
  end

  def queue(%{"burst_id" => id}) do
    case Repo.query!(
           "SELECT occurrence_id::text FROM notification_window_members WHERE window_id=$1 AND state='waiting' ORDER BY obligation_id LIMIT 1",
           [Ecto.UUID.dump!(id)]
         ).rows do
      [[anchor]] -> lookup(Occurrence, anchor)
      [] -> :notification_control
    end
  end

  def queue(%{"case_id" => _}), do: :notification_cases
  def queue(%{"batch_id" => id}), do: lookup(CorrelationBatch, id)
  def queue(%{"occurrence_id" => id}), do: lookup(Occurrence, id)

  defp lookup(schema, id), do: Map.get(assignments(schema, [id]), id, :notification_control)

  defp assignments(_, []), do: %{}

  defp assignments(schema, ids) do
    query =
      from n in schema,
        where: n.id in ^ids,
        select: %{
          id: n.id,
          destination: n.destination,
          sender: fragment("?->'email'->>'from'", n.payload),
          email_id: fragment("?->'email'->>'destination_id'", n.payload),
          name: fragment("?->'webhook_delivery'->>'destination_id'", n.payload),
          hash: fragment("?->'webhook_delivery'->>'destination_hash'", n.payload)
        }

    query =
      if schema == Occurrence do
        from n in query, select_merge: %{class: fragment("?->>'delivery_class'", n.projection)}
      else
        query
      end

    Repo.all(query)
    |> Map.new(fn row ->
      payload = %{
        "email" => %{"from" => row.sender, "destination_id" => row.email_id},
        "webhook_delivery" => %{"destination_id" => row.name, "destination_hash" => row.hash}
      }

      projection = %{"delivery_class" => row[:class]}

      {row.id,
       classify(%{destination: row.destination, payload: payload, projection: projection})}
    end)
  end

  def classify(notice) do
    case NotificationDelivery.enabled?() && NotificationDelivery.route(notice) do
      {:destination, id} ->
        config = Application.fetch_env!(:mondek, :notification_destinations)
        {routine, immediate} = Map.fetch!(producers(config), id)
        if delivery_class(notice) == :immediate, do: immediate, else: routine

      :legacy ->
        if active?(notice.destination), do: :notifications, else: :notification_legacy

      _ ->
        :notification_control
    end
  end

  # Availability already checked the frozen webhook URL fingerprint. Avoid
  # rendering a new snapshot during handover.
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

  # Only change queue metadata under the activation lock. Include interrupted
  # file jobs so Lifeline can rescue them even if their old slot is gone.
  # No execution is released early. Delivery workers recheck after rescue.
  defp movable do
    file? = not is_nil(Application.get_env(:mondek, :notification_destinations))

    from j in Oban.Job,
      where:
        j.worker in @workers and
          (j.state in @waiting or
             (j.state == "executing" and
                (^file? or j.queue in @drain_names or
                   (j.worker == "Mondek.CorrelationDeliveryWorker" and
                      not is_nil(fragment("?->>'case_id'", j.args))))))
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
        %{args: %{"burst_id" => _} = args} ->
          Atom.to_string(queue(args))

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
    if NotificationActivation.current?() do
      producer = queue(job.args)
      target = Atom.to_string(producer)

      cond do
        target != job.queue -> move(job, target)
        NotificationCapacity.ready?(producer) -> perform.()
        true -> {:snooze, 1}
      end
    else
      {:snooze, 1}
    end
  end

  def dispatch(_job, perform), do: perform.()

  defp move(job, target) do
    result =
      Repo.transaction(fn ->
        NotificationActivation.lock!()

        Repo.update_all(
          from(j in Oban.Job,
            where:
              j.id == ^job.id and j.state == "executing" and j.attempted_at == ^job.attempted_at
          ),
          set: [queue: target]
        )
      end)

    case result do
      {:ok, _} -> {:snooze, 0}
      {:error, :stale_notification_config} -> {:snooze, 1}
    end
  end
end
