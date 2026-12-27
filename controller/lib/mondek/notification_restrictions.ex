# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRestrictions do
  @moduledoc """
  Durable denial takes precedence over any comparison grant, including while
  conversion is waiting for activation. Never enter activation from deny/4.
  A cancellation reviews exactly one request at one status and policy revision.
  """
  use Oban.Worker, queue: :notification_comparisons, max_attempts: 20

  require Mondek.Repo

  alias Mondek.{
    NotificationActivation,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationReviewInventory,
    NotificationUrgency,
    Repo
  }

  @salt "notification-restore-v1"

  def deny(request_id, recipient, scope, actor) do
    if Repo.in_transaction?(), do: raise(ArgumentError, "Denial requires its own transaction")
    id = NotificationUrgency.runner_id!(request_id)
    NotificationUrgency.id!(recipient)
    validate_scope!(scope)
    NotificationPolicy.validate_actor!(actor)

    Repo.transaction(
      fn ->
        Repo.query!("SET LOCAL transaction_timeout = '1900ms'")
        Repo.query!("SET LOCAL statement_timeout = '1750ms'")
        key = resolve_scope(scope)
        lock!([recipient], :exclusive)

        result =
          Repo.query!(
            """
            INSERT INTO notification_restrictions (request_id, recipient, requested_scope, scope, actor)
            VALUES ($1::text::uuid, $2, $3, $4, $5) ON CONFLICT DO NOTHING
            """,
            [id, recipient, scope, key, actor]
          )

        if result.num_rows == 1 do
          Oban.insert!(new(%{request_id: id}))
          "pending"
        else
          case fetch(id) do
            %{recipient: ^recipient, requested_scope: ^scope, actor: ^actor, status: status} ->
              status

            _ ->
              Repo.rollback(:request_conflict)
          end
        end
      end,
      timeout: 2000
    )
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] in [:transaction_timeout, :query_canceled, :lock_not_available],
        do: {:error, :denial_timeout},
        else: reraise(error, __STACKTRACE__)

    DBConnection.ConnectionError ->
      {:error, :denial_timeout}
  end

  defp validate_scope!("*"), do: :ok
  defp validate_scope!("output:" <> id), do: canonical_uuid!(id)
  defp validate_scope!("runner:" <> id), do: canonical_uuid!(id)
  defp validate_scope!("coverage:" <> id) when byte_size(id) in 1..512, do: :ok
  defp validate_scope!(_), do: raise(ArgumentError, "Invalid notification scope")

  defp canonical_uuid!(id) do
    if NotificationUrgency.runner_id!(id) != id,
      do: raise(ArgumentError, "Expected canonical UUID")
  end

  @doc "Take as the last lock in admission. Read denial status in a new statement after waiting."
  def guard!(recipients), do: lock!(recipients, :shared)

  defp lock!(recipients, mode) do
    unless Repo.in_transaction?(), do: raise(ArgumentError, "Guard requires a transaction")
    ids = recipients |> Enum.uniq() |> Enum.sort()

    Repo.cached_query!(
      """
      INSERT INTO notification_recipient_guards (recipient)
      SELECT id FROM unnest($1::text[]) AS ids(id) ORDER BY id ON CONFLICT DO NOTHING
      """,
      [ids]
    )

    suffix = if mode == :exclusive, do: "UPDATE", else: "SHARE"

    Repo.query!(
      "SELECT recipient FROM notification_recipient_guards WHERE recipient=ANY($1) ORDER BY recipient FOR " <>
        suffix,
      [ids]
    )

    :ok
  end

  # A stream may be replaced when metadata changes. Resolve its stable
  # publisher and output exactly once. If history has already gone away,
  # deny this recipient entirely until the restriction is reviewed.
  defp resolve_scope("output:" <> id) do
    case Repo.query!(
           """
           SELECT a.runner_id::text, a.source_id, a.source_key, s.result_key
           FROM result_streams s JOIN assignments a ON a.id=s.assignment_id
           WHERE s.id=$1::text::uuid
           """,
           [id]
         ).rows do
      [keys] -> output_key(keys)
      [] -> "*"
    end
  end

  defp resolve_scope(scope), do: scope

  def scope_key("output:" <> _, selector) do
    output_key(Enum.map(~w(runner_id source_id check_key output_key), &selector[&1]))
  end

  def scope_key(id, _), do: id

  defp output_key(keys) do
    if Enum.all?(keys, &is_binary/1), do: "output-key:" <> Jason.encode!(keys), else: "*"
  end

  @doc false
  def by_scope(recipients) do
    Repo.cached_query!(
      "SELECT scope,recipient FROM notification_restrictions WHERE recipient=ANY($1) AND status<>'cancelled'",
      [recipients]
    ).rows
    |> Enum.group_by(&hd/1, &List.last/1)
  end

  def denied?(recipient, scope) do
    scope = resolve_scope(scope)

    Repo.query!(
      """
      SELECT 1 FROM notification_restrictions
      WHERE recipient=$1 AND status <> 'cancelled' AND (scope='*' OR scope=$2 OR $2='*') LIMIT 1
      """,
      [recipient, scope]
    ).num_rows == 1
  end

  def fetch(id) do
    result =
      Repo.query!(
        """
        SELECT request_id::text, recipient, requested_scope, scope, actor, status, inserted_at, effective_at, cancelled_at, cancelled_by, checked_revision
        FROM notification_restrictions WHERE request_id=$1::text::uuid
        """,
        [id]
      )

    case result.rows do
      [] ->
        nil

      [
        [
          id,
          recipient,
          requested_scope,
          scope,
          actor,
          status,
          at,
          effective,
          cancelled,
          by,
          checked
        ]
      ] ->
        %{
          request_id: id,
          recipient: recipient,
          requested_scope: requested_scope,
          scope: scope,
          actor: actor,
          status: status,
          inserted_at: at,
          effective_at: effective,
          cancelled_at: cancelled,
          cancelled_by: by,
          checked_revision: checked
        }
    end
  end

  def review_restore(id) do
    with %{status: state} = row when state != "cancelled" <- fetch(id),
         {:ok, inventory} <- NotificationReviewInventory.read(1) do
      revision = inventory.revision
      mounted = NotificationProjectPreview.mounted_file()
      digest = restoration_digest(row, inventory, mounted)
      token = Phoenix.Token.sign(MondekWeb.Endpoint, @salt, digest)

      scopes =
        for s <- inventory.scopes, row.scope in ["*", scope_key(s.id, s.selector)], do: s.selector

      {:ok, %{restriction: row, revision: revision, affected_scopes: scopes, review_token: token}}
    else
      {:error, _} = error -> error
      _ -> {:error, :not_pending_or_effective}
    end
  end

  defp restoration_digest(row, inventory, mounted) do
    file = Application.get_env(:mondek, :notification_destinations)
    NotificationProjectPreview.digest({:restore, row}, inventory, file, mounted)
  end

  def cancel(id, token, actor) do
    NotificationPolicy.validate_actor!(actor)
    mounted = NotificationProjectPreview.mounted_file()

    NotificationActivation.exclusive(fn ->
      row = fetch(id) || Repo.rollback(:not_found)
      inventory = NotificationReviewInventory.boundary()
      revision = inventory.revision
      digest = restoration_digest(row, inventory, mounted)
      lock!([row.recipient], :exclusive)

      unless Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 900) ==
               {:ok, digest},
             do: Repo.rollback(:stale_review)

      Repo.query!(
        """
        UPDATE notification_restrictions SET status='cancelled', cancelled_by=$2, cancelled_at=clock_timestamp(), checked_revision=$3
        WHERE request_id=$1::text::uuid
        """,
        [id, actor, revision]
      )

      "cancelled"
    end)
  end

  def convert(id) do
    NotificationActivation.exclusive(fn ->
      case fetch(id) do
        %{status: "pending"} ->
          Repo.query!(
            """
            UPDATE notification_restrictions SET status='effective', effective_at=clock_timestamp()
            WHERE request_id=$1::text::uuid AND status='pending'
            """,
            [id]
          )

          "effective"

        row ->
          row && row.status
      end
    end)
  end

  # Lifeline handles abandoned jobs. Repair only requests without a live
  # job, including after administrative deletion or repeated worker crashes.
  def repair! do
    requests =
      Repo.query!("""
      SELECT request_id::text FROM notification_restrictions n
      WHERE n.status='pending' AND NOT EXISTS (
        SELECT FROM oban_jobs j WHERE j.worker='Mondek.NotificationRestrictions'
          AND j.state IN ('available','scheduled','executing','retryable')
          AND j.args->>'request_id'=n.request_id::text)
      ORDER BY n.inserted_at LIMIT 16 FOR UPDATE SKIP LOCKED
      """).rows

    if requests != [], do: Oban.insert_all(for [id] <- requests, do: new(%{request_id: id}))
    length(requests)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => id}, attempt: attempt}) do
    case convert(id) do
      {:ok, _} -> :ok
      {:error, _} -> {:snooze, min(60, Integer.pow(2, min(attempt, 6)))}
    end
  end
end
