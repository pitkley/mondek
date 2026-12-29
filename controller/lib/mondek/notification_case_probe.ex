# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCaseProbe do
  @moduledoc "Offer a parked anchor to the exact case path without direct fallback."
  use Oban.Worker,
    queue: :notifications,
    max_attempts: 100,
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  alias Mondek.{NotificationQueues, NotificationEnvelope, Occurrence, Repo}

  # The cursor tracks offers, never admission. Pending members remain the
  # durable source of work across restarts, refusals and transient errors.
  defstruct after_case: nil, after_anchor: nil, limit: 50, delay: 1000

  @page """
  SELECT DISTINCT cm.case_id FROM notification_window_members m
  JOIN correlation_memberships cm ON cm.incident_id=m.incident_id AND cm.ended_at IS NULL
  JOIN correlation_cases c ON c.id=cm.case_id AND c.batching_enabled
  WHERE m.due_at IS NOT NULL AND NOT m.release_pending AND NOT m.frozen
    AND ($1::uuid IS NULL OR cm.case_id>$1 OR ($2 AND cm.case_id=$1))
  ORDER BY cm.case_id LIMIT $3
  """

  # If the active-member join times out, advance through the UUID index
  # alone. The grouping query still checks active membership and opt-in.
  @seek """
  SELECT id FROM correlation_cases
  WHERE id >= coalesce($1::uuid,'00000000-0000-0000-0000-000000000000')
    AND ($2 OR id IS DISTINCT FROM $1)
  ORDER BY id LIMIT $3
  """

  # A peer can be a condition or an ordinary occurrence without a window.
  # Compare the transport payload itself, never a window-only digest.
  @groups """
  WITH eligible AS (
    SELECT cm.case_id,cm.id AS membership,o.id,o.destination,
      o.projection->>'recipient' AS recipient,o.projection->>'endpoint' AS endpoint,
      o.projection->>'revision' AS revision,o.payload-'occurrence_id' AS transport,
      m.first_at, m.due_at IS NOT NULL AND m.incident_id=cm.incident_id
        AND m.recipient=o.projection->>'recipient' AND m.endpoint=o.projection->>'endpoint' AS anchor
    FROM correlation_memberships cm
    JOIN correlation_cases c ON c.id=cm.case_id AND c.batching_enabled
    JOIN occurrences o ON o.incident_id=cm.incident_id OR o.condition_incident_id=cm.condition_incident_id
    LEFT JOIN notification_window_members m ON m.occurrence_id=o.id
    WHERE cm.case_id=ANY($1) AND cm.ended_at IS NULL
      AND o.status='pending' AND o.message_version=1
      AND o.transport_expires_at IS NULL AND o.held_job_id IS NULL
      AND o.projection->>'revision' IS NOT NULL
      AND o.projection->>'exact_case_eligible'='true'
      AND o.projection->>'purpose'='failure' AND o.projection->>'delivery_class'='routine'
      AND o.projection->>'protected'='false' AND o.projection->>'episode' IS NULL
      AND (m.occurrence_id IS NULL OR
        (NOT m.release_pending AND NOT m.frozen AND (m.due_at IS NOT NULL OR m.case_taken)))
  ), grouped AS (
    SELECT case_id,(array_agg(id ORDER BY first_at,id) FILTER (WHERE anchor))[1] AS leader
    FROM eligible GROUP BY case_id,recipient,endpoint,revision,destination,transport
    HAVING count(DISTINCT membership)>1
  )
  SELECT case_id,leader FROM grouped WHERE leader IS NOT NULL
    AND ($2::uuid IS NULL OR case_id<>$2 OR leader>$3)
  ORDER BY case_id,leader LIMIT 51
  """

  @doc false
  def page_sql, do: @page
  @doc false
  def groups_sql, do: @groups

  def tick(state \\ %__MODULE__{}) do
    params = [state.after_case, state.after_anchor != nil, state.limit]

    case bounded(@page, params) do
      :timeout ->
        case bounded(@seek, params) do
          :timeout ->
            backoff(state)

          [] ->
            backoff(%{state | after_case: nil, after_anchor: nil, limit: 50})

          rows ->
            next = offer(state, Enum.map(rows, &hd/1))
            backoff(%{next | delay: state.delay})
        end

      [] ->
        # Wrapping past a timed-out singleton is not a successful retry.
        if state.after_case, do: %__MODULE__{delay: state.delay}, else: %__MODULE__{}

      rows ->
        offer(state, Enum.map(rows, &hd/1))
    end
  end

  defp offer(state, ids) do
    resume = if state.after_anchor, do: state.after_case

    result = bounded(@groups, [ids, resume, state.after_anchor])

    for [_, id] <- offers(result) do
      args = %{"occurrence_id" => Ecto.UUID.load!(id)}
      Oban.insert!(new(args, queue: NotificationQueues.queue(args), priority: 3))
    end

    advance(state, ids, result)
  end

  defp offers(:timeout), do: []
  defp offers(rows), do: Enum.take(rows, 50)

  @doc false
  def advance(state, [id], :timeout) do
    # A pathological case must not pin the cursor forever.
    backoff(%{state | after_case: id, after_anchor: nil, limit: 50})
  end

  def advance(state, ids, :timeout) do
    # Narrow the page at the usual cadence until the slow case is isolated.
    %{state | limit: div(length(ids), 2)}
  end

  def advance(state, ids, rows) do
    # Grow a successful page gradually to avoid repeatedly rediscovering
    # the same slow case at the end of a full page.
    next = %__MODULE__{limit: min(50, state.limit * 2)}

    cond do
      length(rows) > 50 ->
        [key, anchor] = Enum.at(rows, 49)
        %{next | after_case: key, after_anchor: anchor}

      length(ids) < state.limit ->
        %__MODULE__{}

      true ->
        %{next | after_case: List.last(ids)}
    end
  end

  defp backoff(state), do: %{state | delay: min(state.delay * 2, 8000)}

  defp bounded(sql, params) do
    {:ok, rows} =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL statement_timeout = '100ms'")
        Repo.query!(sql, params).rows
      end)

    rows
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :query_canceled,
        do: :timeout,
        else: reraise(error, __STACKTRACE__)
  end

  @impl true
  def perform(%{args: %{"receipt" => _}} = job), do: Mondek.RoutedNotificationWorker.perform(job)

  def perform(job) do
    NotificationQueues.dispatch(job, fn ->
      case Repo.get(Occurrence, job.args["occurrence_id"]) do
        %Occurrence{status: "pending", collection_revision: rev} = row when not is_nil(rev) ->
          case NotificationEnvelope.candidates(row) do
            [] -> :ok
            peers -> Mondek.RoutedNotificationWorker.group(job, row, peers, :routine)
          end

        _ ->
          :ok
      end
    end)
  end

  # All native owners and the case are already locked. Never take a
  # release-pending child or a frozen member away from its closer.
  def lock!(rows, leader) do
    ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

    Repo.query!(
      """
      SELECT w.id FROM notification_windows w WHERE w.id IN
        (SELECT window_id FROM notification_window_members WHERE occurrence_id=ANY($1))
      ORDER BY partition_key,id FOR UPDATE
      """,
      [ids]
    )

    excluded =
      Repo.query!(
        """
        SELECT occurrence_id::text,release_pending OR frozen OR (due_at IS NULL AND NOT case_taken)
        FROM notification_window_members WHERE occurrence_id=ANY($1)
        ORDER BY obligation_id FOR UPDATE
        """,
        [ids]
      ).rows
      |> Enum.filter(&List.last/1)
      |> MapSet.new(&hd/1)

    if MapSet.member?(excluded, leader), do: Repo.rollback(:busy)
    Enum.reject(rows, &MapSet.member?(excluded, &1.id))
  end

  def take!(admitted, id) do
    tokens = Enum.map(admitted, fn {_, a} -> Ecto.UUID.dump!(a.id) end)

    Repo.query!("UPDATE notification_claims SET kind='case',claimant=$1 WHERE token=ANY($2)", [
      Ecto.UUID.dump!(id),
      tokens
    ])

    ids = for {o, _} <- admitted, do: Ecto.UUID.dump!(o.id)

    moved =
      Repo.query!(
        """
          UPDATE notification_window_members SET state='ended',case_taken=true,due_at=NULL,
            released_at=statement_timestamp(),release_reason='case'
          WHERE occurrence_id=ANY($1) AND due_at IS NOT NULL AND NOT release_pending AND NOT frozen
          RETURNING window_id,job_id,occurrence_id
        """,
        [ids]
      ).rows

    if moved != [] do
      Repo.query!(
        "UPDATE occurrences SET collection_revision=NULL,collection_dirty=false WHERE id=ANY($1)",
        [Enum.map(moved, &List.last/1)]
      )

      Repo.query!(
        "UPDATE oban_jobs SET scheduled_at=statement_timestamp()+interval '30 seconds' WHERE id=ANY($1) AND state='scheduled'",
        [Enum.map(moved, &Enum.at(&1, 1))]
      )

      Repo.query!(
        """
          UPDATE notification_windows w SET generation=generation+1,
            state=CASE WHEN EXISTS(SELECT FROM notification_window_members m WHERE m.window_id=w.id AND m.state='waiting')
              THEN state ELSE 'empty' END WHERE id=ANY($1)
        """,
        [Enum.map(moved, &hd/1)]
      )
    end
  end
end
