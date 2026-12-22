# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordNotificationEvents do
  use Ecto.Migration

  def change do
    create table(:notification_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :kind, :text, null: false
      add :owner_id, :uuid, null: false
      add :replay_key, :text, null: false
      add :generation, :bigint, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:notification_events, [:kind, :owner_id, :replay_key])
    create index(:notification_events, [:inserted_at, :id])

    create table(:notification_event_facts, primary_key: false) do
      add :id, :bigserial, primary_key: true

      add :event_id, references(:notification_events, type: :uuid, on_delete: :delete_all),
        null: false

      add :destination_identity, :text, null: false
      add :destination_id, :text
      add :native_id, :text, null: false
      add :outcome, :text, null: false
      add :reason, :text, null: false
    end

    create constraint(:notification_event_facts, :valid_delivery_outcome,
             check: "outcome IN ('created','deferred','suppressed','covered','skipped')"
           )

    create unique_index(
             :notification_event_facts,
             [:event_id, :destination_identity, :native_id, :reason],
             name: :notification_event_native_outcome
           )

    create index(:notification_event_facts, [:native_id], where: "reason = 'coalesced_member'")

    # Each occurrence already pins an immutable obligation, version and
    # native/case receipts. Keep the decision after suppression compaction.
    create table(:notification_event_messages, primary_key: false) do
      add :fact_id, references(:notification_event_facts, type: :bigint, on_delete: :delete_all),
        primary_key: true

      add :occurrence_id, references(:occurrences, type: :uuid, on_delete: :delete_all),
        primary_key: true
    end

    create index(:notification_event_messages, [:occurrence_id])
  end
end
