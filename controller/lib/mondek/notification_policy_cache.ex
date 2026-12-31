# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPolicyCache do
  @moduledoc """
  FIFO of immutable routing inputs shared by local workers. A Repo process
  names one database lifetime. Restore with controllers stopped. Test fixtures
  that truncate history must also restart the owner before reusing revisions.
  """
  use GenServer
  alias Mondek.{NotificationPolicy, NotificationProject, Repo}

  @limit 4

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Staging already knows the pinned revision before taking locks. Avoid
  # copying the project just to find out whether it needs warming.
  def warm!(revision) do
    unless member?(key(revision)), do: fetch!(revision)
    :ok
  end

  defp member?(key) do
    :ets.member(__MODULE__, key)
  rescue
    ArgumentError -> false
  end

  defp key(revision), do: {GenServer.whereis(Repo.get_dynamic_repo()), revision}

  # Ingestion holds the activation lock across all reports. Lazily retain one
  # project for that upload only, even if the shared table is cold or evicted.
  # Never copy a transaction-local miss into the shared table.
  def during_upload(fun) do
    previous = Process.put(__MODULE__, :empty)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  def capture_project!(revision) do
    case Process.get(__MODULE__) do
      {^revision, project} ->
        project

      nil ->
        elem(fetch!(revision), 1)

      _ ->
        {_, project} = fetch!(revision)
        Process.put(__MODULE__, {revision, project})
        project
    end
  end

  def fetch!(revision) do
    table = :ets.whereis(__MODULE__)
    key = key(revision)

    case lookup(table, key) do
      [{_, value}] ->
        value

      [] ->
        value = load!(revision)
        # Never checkout a second connection or publish a provisional revision.
        if table != :undefined and not Repo.in_transaction?(), do: publish(table, key, value)
        value
    end
  end

  defp load!(revision) do
    case NotificationPolicy.snapshot!(revision) do
      nil ->
        {nil, nil}

      snapshot ->
        {Map.delete(snapshot, :manifest), NotificationProject.compile_preview!(snapshot.manifest)}
    end
  end

  defp lookup(table, key) do
    :ets.lookup(table, key)
  rescue
    # Owner unavailable or restarted during lookup.
    ArgumentError -> []
  end

  defp publish(table, key, value) do
    GenServer.call(__MODULE__, {table, key, value})
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, []}
  end

  @impl true
  def handle_call({table, key, value}, _, keys) do
    # A fill started before an owner restart belongs to the old table.
    if table == :ets.whereis(__MODULE__) and key not in keys do
      {keep, evict} = Enum.split(keys, @limit - 1)
      Enum.each(evict, &:ets.delete(table, &1))
      :ets.insert(table, {key, value})
      {:reply, :ok, [key | keep]}
    else
      {:reply, :ok, keys}
    end
  end
end
