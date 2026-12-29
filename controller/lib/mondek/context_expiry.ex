# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextExpiry do
  @moduledoc """
  Wake expiring output evidence even when no delivery or new measurement exists.
  The evidence index is the durable queue. Discovery grants no ownership and
  the first scan after startup picks up work missed while the controller was down.
  """
  use GenServer
  import Ecto.Query
  require Logger

  alias Mondek.{
    Assignment,
    Conditions,
    ContextEvidence,
    ContextReassessment,
    Correlations,
    Maintenance,
    NotificationActivation,
    NotificationScheduler,
    Repo,
    ResultStream
  }

  @interval 1_000
  @streams 512
  @keys_per_stream 8

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init([]), do: {:ok, nil, {:continue, :scan}}

  @impl true
  def handle_continue(:scan, cursor) do
    next = next_scan(cursor)
    Process.send_after(self(), :scan, if(next, do: 10, else: @interval))
    {:noreply, next}
  end

  @impl true
  def handle_info(:scan, state), do: {:noreply, state, {:continue, :scan}}

  defp next_scan(cursor) do
    {_result, next} = scan(cursor, nil)
    next
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Output context expiry interrupted (#{inspect(error.__struct__)}), retrying")
      nil
  end

  @doc "Consume the first bounded batch at a fixed time in controlled-clock tests."
  def tick(at), do: elem(scan(nil, at), 0)

  # Advance on discovery, including past a page consisting only of locked
  # owners. Wrap after exhausting the due range to revisit skipped versions.
  defp scan(cursor, at) do
    due =
      if at,
        do: dynamic([e], e.expires_at <= ^at),
        else: dynamic([e], e.expires_at <= fragment("statement_timestamp() AT TIME ZONE 'UTC'"))

    page =
      from e in ContextEvidence,
        where: ^due,
        order_by: [e.expires_at, e.stream_id],
        limit: @streams * @keys_per_stream,
        select: {e.expires_at, e.stream_id}

    candidates =
      page
      |> after_cursor(cursor)
      |> Repo.all()
      |> Enum.uniq_by(&elem(&1, 1))
      |> Enum.take(@streams)

    if candidates == [] do
      {{:ok, 0}, nil}
    else
      ids = Enum.map(candidates, &elem(&1, 1))
      next = if length(ids) == @streams, do: List.last(candidates)
      {Repo.transaction(fn -> process!(ids, at) end), next}
    end
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {expires, id}) do
    where(
      query,
      [e],
      fragment(
        "(?, ?) > (?, ?)",
        e.expires_at,
        e.stream_id,
        type(^expires, :utc_datetime_usec),
        type(^id, :binary_id)
      )
    )
  end

  defp process!(candidates, at) do
    Repo.query!("SET LOCAL lock_timeout = '100ms'")
    NotificationActivation.lock!()
    # Do not let two scans split a single shared expiry between transactions.
    if Repo.query!("SELECT pg_try_advisory_xact_lock(774023)").rows == [[true]] do
      consume!(candidates, at)
    else
      0
    end
  end

  defp consume!(candidates, at) do
    Maintenance.lock!(:shared)
    Correlations.lock!(:shared)

    owners = from s in ResultStream, where: s.id in ^candidates, select: s.assignment_id

    locked =
      Repo.all(
        from a in Assignment,
          where: a.id in subquery(owners),
          order_by: a.id,
          select: a.id,
          lock: "FOR UPDATE SKIP LOCKED"
      )

    streams = eligible_streams(candidates, locked)

    # A writer may have refreshed or invalidated a candidate after discovery.
    # Consume only versions still due after taking the native locks. Recording
    # once for the batch coalesces all contributors of a shared incident.
    now = at || NotificationScheduler.now()
    transitions = ContextEvidence.expire!(streams, now)
    if transitions != [], do: ContextReassessment.record!(transitions, now)
    length(transitions)
  end

  # Use native condition stripes in the same ascending order as writers.
  # A busy stripe postpones only its own contributions.
  defp eligible_streams(candidates, locked) do
    rows =
      Repo.all(
        from s in ResultStream,
          where: s.id in ^candidates and s.assignment_id in ^locked,
          select: {s.id, s.condition, s.environment}
      )

    owners =
      Enum.group_by(
        rows,
        fn
          {_, nil, _} ->
            nil

          {_, identity, env} ->
            hd(Conditions.lock_stripes([Map.put(identity, "environment", env)]))
        end,
        &elem(&1, 0)
      )

    stripes = owners |> Map.keys() |> Enum.reject(&is_nil/1) |> Enum.sort()
    # Two-key advisory namespace shared with Conditions.lock_keys!/1.
    held =
      Repo.query!(
        "SELECT stripe FROM unnest($1::int[]) AS stripe WHERE pg_try_advisory_xact_lock(931741, stripe)",
        [stripes]
      )

    Map.get(owners, nil, []) ++
      Enum.flat_map(held.rows, fn [stripe] -> Map.fetch!(owners, stripe) end)
  end
end
