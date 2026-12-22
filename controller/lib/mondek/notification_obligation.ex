# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationObligation do
  @moduledoc """
  One durable delivery identity across immutable messages. The first occurrence
  supplies its UUID. Writers serialize on the native owner, then the occurrence.
  """
  use Ecto.Schema
  import Ecto.Query

  alias Mondek.{
    Attempt,
    CorrelationAttempt,
    CorrelationCredit,
    CorrelationReservation,
    Occurrence,
    Repo
  }

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "notification_obligations" do
    field :owner_kind, :string
    field :owner_id, Ecto.UUID
    field :evidence_key, :string
    field :recipient, :string
    field :destination_identity, :string
    field :purpose, :string
    field :boundary, :string
    field :legacy_uncredited, :boolean
  end

  def current?(o) do
    not Repo.exists?(
      from m in Occurrence,
        where: m.obligation_id == ^o.obligation_id and m.message_version > ^o.message_version
    )
  end

  def attempted?(id) do
    Repo.exists?(from t in Attempt, where: t.occurrence_id == ^id) or
      Repo.exists?(
        from r in CorrelationReservation,
          join: t in CorrelationAttempt,
          on: t.batch_id == r.batch_id,
          where: r.occurrence_id == ^id and t.kind == "failure"
      )
  end

  # Rebind the existing job in place, including the executing job. A restart
  # or snooze must see the successor without resetting the Oban attempt count.
  def transfer!(previous, successor, ids \\ nil) do
    Mondek.NotificationEvent.split!(previous, successor, ids)
    # The successor inherits elapsed eligibility time. Its own admission
    # records fresh gates, while the superseded version no longer owns a wake.
    Repo.query!(
      """
      WITH prior AS (
        UPDATE occurrences SET held_job_id = NULL, next_due_at = NULL, hold_reasons = NULL
        WHERE id = $1 RETURNING first_eligible_at
      )
      UPDATE occurrences SET first_eligible_at = prior.first_eligible_at FROM prior
      WHERE id = $2 AND prior.first_eligible_at IS NOT NULL
      """,
      [Ecto.UUID.dump!(previous.id), Ecto.UUID.dump!(successor.id)]
    )

    {moved, _} =
      Repo.update_all(from(c in CorrelationCredit, where: c.occurrence_id == ^previous.id),
        set: [occurrence_id: successor.id]
      )

    if moved == 0 and not Repo.get!(__MODULE__, previous.obligation_id).legacy_uncredited,
      do: Repo.rollback(:missing_delivery_credit)

    {1, _} =
      Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == "Mondek.NotificationWorker" and
              j.state in ["available", "scheduled", "retryable", "executing"] and
              fragment("?->>'occurrence_id' = ?", j.args, ^previous.id),
          update: [
            set: [
              args:
                fragment(
                  "jsonb_set(?, '{occurrence_id}', to_jsonb(?::text))",
                  j.args,
                  ^successor.id
                )
            ]
          ]
        ),
        []
      )
  end
end
