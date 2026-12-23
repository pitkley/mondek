# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ExhaustedNotifications do
  @moduledoc """
  Reviewed decisions for exhausted named deliveries. A retry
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

  @destination_salt "destination-exhaustion-v1"
  @page_size 50

  # Comparison exercises use the same tables but must never become actionable.
  @exhausted """
    FROM occurrences o
    JOIN notification_policy_snapshots p ON p.revision=(o.projection->>'revision')::bigint
    JOIN correlation_credits c ON c.occurrence_id=o.id
    WHERE o.status='exhausted' AND o.projection IS NOT NULL AND p.live
  """

  # A fixed-size digest lets routing health see changed sets of the same
  # size without persisting thousands of identifiers per operator summary.
  def health do
    [[count, digest]] =
      Repo.query!("""
      SELECT count(*), encode(sha256(string_agg(uuid_send(o.id)||int8send(c.epoch),''::bytea ORDER BY o.id)), 'hex')
      #{@exhausted}
      """).rows

    {count, digest}
  end

  def list(destination, cursor) do
    page = snapshot(destination, cursor)
    {:ok, %{items: page.items, next_cursor: page.next_cursor, count: page.count}}
  end

  def review_destination(destination, action, actor) when action in ~w(retry abandon) do
    NotificationPolicy.validate_actor!(actor)
    page = snapshot(destination, nil)

    cond do
      not page.live ->
        {:error, :inactive_route}

      page.count == 0 ->
        {:error, :not_exhausted}

      true ->
        budget = budget(action)
        context = {actor, destination, action, page.revision, budget}

        {:ok,
         %{
           destination: destination,
           action: action,
           count: page.count,
           closures: page.closures,
           new_budget: budget,
           warning: warning(%{action: action, purpose: if(page.closures > 0, do: "closure")}),
           review_token: sign(context, nil, page.digest)
         }}
    end
  end

  def resolve_destination(destination, action, token, actor) when action in ~w(retry abandon) do
    NotificationPolicy.validate_actor!(actor)

    with {:ok, {cursor, claim}} <-
           Phoenix.Token.verify(MondekWeb.Endpoint, @destination_salt, token, max_age: 300),
         %{live: true, count: n} = page when n > 0 <- snapshot(destination, cursor),
         budget = budget(action),
         context = {actor, destination, action, page.revision, budget},
         true <- claim == fingerprint({context, page.digest}) do
      ids = Enum.map(page.items, & &1["id"])
      operation = {:members, Map.new(page.items, &{&1["id"], &1}), page.revision, budget}
      outcomes = change(ids, action, actor, operation)

      results =
        for id <- ids do
          case Map.fetch!(outcomes, id) do
            {:ok, result} -> result
            {:error, reason} -> %{id: id, status: "skipped", reason: to_string(reason)}
          end
        end

      next = if page.next_cursor, do: sign(context, page.next_cursor, page.remaining_digest)
      {:ok, %{items: results, remaining: page.count - length(results), next_token: next}}
    else
      _ -> {:error, :stale_review}
    end
  end

  defp sign(context, cursor, digest) do
    Phoenix.Token.sign(
      MondekWeb.Endpoint,
      @destination_salt,
      {cursor, fingerprint({context, digest})}
    )
  end

  defp fingerprint(value),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))

  # Take membership, the first page and the remainder from one statement
  # snapshot. A continuation authorizes only the reviewed tail. Rechecking
  # each immutable version and its epoch under its own owner lock also
  # fences concurrent confirmations and retry/receipt races.
  defp snapshot(destination, cursor) do
    [[count, closures, digest, tail, items, revision, live]] =
      Repo.query!(
        """
          WITH members AS (
            SELECT o.id, c.epoch, c.spent, o.projection->>'recipient' AS recipient,
                   o.projection->>'purpose' AS purpose, o.projection->>'destination' AS destination,
                   row_number() OVER (ORDER BY o.id) AS pos,
                   uuid_send(o.id)||int8send(c.epoch)||int4send(c.spent) AS identity
            #{@exhausted}
            AND o.projection->>'destination'=$1 AND ($2::uuid IS NULL OR o.id>$2)
          )
          SELECT count(*), count(*) FILTER (WHERE purpose='closure'),
                 sha256(string_agg(identity,''::bytea ORDER BY id)),
                 sha256(string_agg(identity,''::bytea ORDER BY id) FILTER (WHERE pos>$3)),
                 jsonb_agg(jsonb_build_object('id',id,'epoch',epoch,'spent',spent,
                     'recipient',recipient,'purpose',purpose,'destination',destination)
                     ORDER BY id) FILTER (WHERE pos<=$3),
                 (SELECT revision FROM notification_policy_pointer),
                 (SELECT live FROM notification_policy_pointer JOIN notification_policy_snapshots USING(revision))
          FROM members
        """,
        [destination, cursor && Ecto.UUID.dump!(cursor), @page_size]
      ).rows

    %{
      count: count,
      closures: closures,
      digest: digest,
      remaining_digest: tail,
      items: items || [],
      revision: revision,
      live: live,
      next_cursor: if(tail, do: List.last(items)["id"])
    }
  end

  defp budget("retry"), do: Application.get_env(:mondek, :notification_max_attempts, 100)
  defp budget("abandon"), do: 0

  def review(id, action, actor), do: change(id, action, actor, :review)
  def resolve(id, action, token, actor), do: change(id, action, actor, {:resolve, token})

  defp change(selection, action, actor, operation) when action in ~w(retry abandon) do
    NotificationPolicy.validate_actor!(actor)

    NotificationQualification.with_exhausted(selection, action, fn row, revision, state ->
      id = row.id

      credit =
        Repo.one!(from c in CorrelationCredit, where: c.occurrence_id == ^id, lock: "FOR UPDATE")

      jobs = prior_jobs(row)

      budget = budget(action)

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

          apply_member(row, details, actor, revision, jobs)

        {:members, items, expected_revision, expected_budget} ->
          item = Map.fetch!(items, id)

          unless revision == expected_revision and budget == expected_budget and
                   item["destination"] == details.destination and item["epoch"] == details.epoch and
                   item["spent"] == details.spent,
                 do: Repo.rollback(:stale_review)

          apply_member(row, details, actor, revision, jobs)
      end
    end)
  end

  defp change(_, _, _, _), do: {:error, :invalid_action}

  defp apply_member(row, details, actor, revision, jobs) do
    audit!(details, actor, revision)
    for job <- jobs, do: :ok = Oban.cancel_job(job.id)
    %{id: details.id, status: settle!(row, details.action, details.new_budget)}
  end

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

    dispatches =
      from o in Occurrence,
        where: o.obligation_id == ^row.obligation_id,
        select: fragment("?.monitoring_dispatch_id", o)

    jobs =
      Repo.all(
        from j in Oban.Job,
          where:
            j.worker == "Mondek.RoutedNotificationWorker" and
              j.state in ~w(available scheduled executing retryable) and
              (fragment("?->>'occurrence_id'", j.args) in subquery(versions) or
                 j.id in subquery(dispatches)),
          order_by: j.id,
          lock: "FOR UPDATE"
      )

    if Enum.any?(jobs, &(&1.state == "executing" or Map.has_key?(&1.args, "receipt"))),
      do: Repo.rollback(:delivery_in_progress)

    # The anchor can be exhausted while its scheduled group still owns
    # other held interruptions. Retrying reassigns only this member.
    Enum.reject(jobs, &Map.has_key?(&1.args, "monitoring_event"))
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
    row = Monitoring.change(row, %{status: "pending"})

    if row.monitoring_incident_id,
      do: Mondek.MonitoringDispatch.retry!(row),
      else: RoutedNotificationWorker.enqueue!(row)

    "pending"
  end

  defp settle!(row, "abandon", _) do
    Monitoring.change(row, %{status: "superseded"})
    "abandoned"
  end
end
