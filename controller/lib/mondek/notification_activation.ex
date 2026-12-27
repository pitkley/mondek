# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationActivation do
  @moduledoc """
  Serialize startup with destination selection and attempt admission. Each
  successful start gets its own generation, even for an unchanged file.
  """
  require Logger
  require Mondek.Repo

  alias Mondek.{NotificationDelivery, NotificationOwnership, NotificationQueues, Repo}

  @live_timeout 2_000

  def child_spec(_),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}, restart: :temporary}

  def start_link(_) do
    case activate() do
      {:ok, binding} ->
        :ok = Mondek.NotificationCapacity.reconcile()
        Application.put_env(:mondek, :notification_generation, binding)
        :ignore

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def activate do
    Repo.transaction(
      fn ->
        writer_gate!()

        [[previous, routing, owners]] =
          Repo.query!(
            "SELECT file_revision, routing, mailboxes FROM notification_activation FOR UPDATE"
          ).rows

        file = Application.get_env(:mondek, :notification_destinations)

        {revision, content, mailboxes} =
          case validate(file, previous, routing, owners) do
            {:ok, state} ->
              state

            {:error, reason} ->
              if NotificationDelivery.enabled?(), do: Repo.rollback(reason)
              Logger.warning("Notification routing remains paused: " <> reason)
              # Never treat a missing or rejected file as authorization to use
              # legacy settings when checking restoration during a pause.
              Application.put_env(:mondek, :notification_destinations, :invalid)
              Application.delete_env(:mondek, :webhook)
              Application.delete_env(:mondek, :smtp)
              {previous, routing, owners}
          end

        NotificationQueues.reassign()

        if NotificationDelivery.enabled?() do
          Repo.query!("""
            UPDATE occurrences SET gate_revision=gate_revision+1
            WHERE projection IS NOT NULL AND held_job_id IS NOT NULL
              AND 'delivery_paused'=ANY(hold_reasons)
          """)
        end

        [[generation]] =
          Repo.query!(
            """
            UPDATE notification_activation
            SET generation=generation+1, file_revision=$1, routing=$2, mailboxes=$3
            RETURNING generation
            """,
            [revision, content, mailboxes]
          ).rows

        # Delivered only on commit. The listener verifies authority in the
        # database again so delayed or duplicate hints are harmless.
        Repo.query!("SELECT pg_notify('public.oban_mondek_activation', '{}')")
        {generation, revision}
      end,
      timeout: :infinity
    )
  end

  # The caller reads the private file before entering this transaction.
  # This is a point-in-time check only. Startup always validates again.
  def preview(file) do
    Repo.transaction(fn ->
      lock!()

      [[previous, routing, owners]] =
        Repo.query!("SELECT file_revision, routing, mailboxes FROM notification_activation").rows

      case validate(file, previous, routing, owners) do
        {:ok, _} ->
          if Mondek.NotificationPolicy.live?() do
            snapshot =
              Mondek.NotificationPolicy.snapshot!(Mondek.NotificationPolicy.active_revision!())

            if is_nil(file) or
                 Map.take(endpoint_identities(file), Map.keys(snapshot.endpoints)) !=
                   snapshot.endpoints do
              Repo.rollback(
                "The mounted file is missing or changes a reviewed route or operator endpoint. Review the project before restarting."
              )
            end
          end

          file.revision

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  @doc false
  def endpoint_identities(file) do
    Map.new(file.destinations, fn
      {id, %{type: :webhook, url: url}} ->
        {id, %{"webhook" => Mondek.WebhookNotification.fingerprint(url)}}

      {id, %{type: :smtp, to: mailbox}} ->
        {id,
         %{
           "smtp" => NotificationOwnership.key(%{destination: "mailto:" <> mailbox, payload: %{}})
         }}
    end)
  end

  defp validate(nil, nil, _, _), do: {:ok, {nil, %{}, %{}}}

  defp validate(nil, previous, _, _),
    do:
      {:error,
       "Restore the notification file at revision #{previous} or higher before enabling delivery"}

  defp validate(:invalid, _, _, _), do: {:error, "Invalid notification file"}

  defp validate(file, previous, routing, owners) do
    endpoints = endpoint_identities(file)

    # Preserve the canonical representation of existing single selections.
    selection =
      case file do
        %{active_ids: [_, _ | _] = ids} -> Enum.sort(ids)
        _ -> file.active
      end

    content = %{"active" => selection, "destinations" => endpoints}

    cond do
      previous && file.revision < previous ->
        {:error,
         "Notification revision #{file.revision} is older than #{previous}. Use a higher revision to roll back"}

      file.revision == previous and content != routing ->
        {:error, "Notification routing changed at revision #{previous}. Increase the revision"}

      file.revision == previous ->
        {:ok, {previous, routing, owners}}

      true ->
        current = for {id, %{"smtp" => key}} <- endpoints, into: %{}, do: {key, id}
        retained = retained_mailboxes(owners, current)

        case Enum.find(retained, fn {key, id} ->
               Map.has_key?(current, key) and current[key] != id
             end) do
          nil ->
            {:ok, {file.revision, content, Map.merge(retained, current)}}

          {_, id} ->
            {:error,
             "This SMTP mailbox still belongs to destination #{id}. Restore its original ID"}
        end
    end
  end

  defp retained_mailboxes(owners, current) do
    changed = for {key, id} <- owners, current[key] != id, do: key

    if changed == [] do
      owners
    else
      # Legacy ownership uses mailbox identity, even after an ID is removed.
      # Flap state can outlive a retained occurrence.
      keys =
        Repo.query!(
          """
          SELECT key FROM unnest($1::text[]) AS keys(key)
          WHERE EXISTS (SELECT FROM notification_obligations WHERE destination_identity=key)
             OR EXISTS (SELECT FROM correlation_batches WHERE mondek_recipient(destination,payload)=key)
             OR EXISTS (SELECT FROM result_streams WHERE retired_at IS NULL AND (
                  jsonb_exists(flap_delivery->'recipients',key) OR
                  jsonb_exists(flap_delivery->'deferred_targets',key) OR
                  mondek_recipient(flap_delivery#>>'{deferred_target,destination}', '{}'::jsonb)=key))
          """,
          [changed]
        ).rows

      Map.take(owners, List.flatten(keys))
    end
  end

  # Generation zero belongs only to freshly migrated, unstarted databases
  # used by isolated profiles. Normal startup always binds a positive generation.
  defp bound, do: Application.get_env(:mondek, :notification_generation, {0, nil})

  # DBConnection can wait for its pool polling interval before noticing an
  # expired checkout. Bound the whole probe as well as the single query, while
  # letting short bursts queue normally. Compose allows three seconds.
  def readiness do
    repo = Repo.get_dynamic_repo()

    probe =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)
        check_generation()
      end)

    case Task.yield(probe, 1500) || Task.shutdown(probe, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :database_unavailable}
    end
  end

  defp check_generation do
    {generation, revision} = bound()

    case Repo.query("SELECT generation,file_revision FROM notification_activation", [],
           timeout: 1000,
           checkout_retries: 0
         ) do
      {:ok, %{rows: [[^generation, ^revision]]}} -> :ok
      {:ok, _} -> {:error, :stale_notification_config}
      {:error, _} -> {:error, :database_unavailable}
    end
  rescue
    _ in [DBConnection.ConnectionError, Postgrex.Error, RuntimeError] ->
      {:error, :database_unavailable}
  catch
    :exit, _ -> {:error, :database_unavailable}
  end

  def current? do
    {generation, revision} = bound()

    Repo.query!("SELECT generation,file_revision FROM notification_activation").rows == [
      [generation, revision]
    ]
  end

  # A queued exclusive advisory request prevents later readers from repeatedly
  # bypassing the writer on the singleton tuple. Never reverse these two locks.
  defp writer_gate!, do: Repo.query!("SELECT pg_advisory_xact_lock(774022)")

  @doc "Take shared activation at the beginning of a planning or admission transaction."
  def lock! do
    Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774022)")
    check_binding!(:shared)
  end

  @doc """
  Run one bounded live revision transaction without changing startup generation.
  Prepare the proposal before calling. On timeout, reread the durable revision
  and request ID before retrying because the commit response may have been lost.
  """
  def exclusive(fun) when is_function(fun, 0) do
    if Repo.in_transaction?(), do: raise(ArgumentError, "Activation requires its own transaction")

    Repo.transaction(
      fn ->
        # PostgreSQL bounds the whole transaction, even if a series of short
        # statements individually fit. Cancel ordinary waits before disconnect.
        Repo.query!("SET LOCAL transaction_timeout = '1900ms'")
        Repo.query!("SET LOCAL statement_timeout = '1750ms'")
        writer_gate!()
        check_binding!(:exclusive)
        fun.()
      end,
      timeout: @live_timeout
    )
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] in [:transaction_timeout, :query_canceled, :lock_not_available],
        do: {:error, :activation_timeout},
        else: reraise(error, __STACKTRACE__)

    DBConnection.ConnectionError ->
      {:error, :activation_timeout}
  end

  defp check_binding!(mode) do
    {generation, revision} = bound()

    result =
      case mode do
        :shared ->
          Repo.cached_query!(
            "SELECT generation,file_revision FROM notification_activation FOR SHARE"
          )

        :exclusive ->
          Repo.query!("SELECT generation,file_revision FROM notification_activation FOR UPDATE")
      end

    unless result.rows == [[generation, revision]],
      do: Repo.rollback(:stale_notification_config)

    :ok
  end
end
