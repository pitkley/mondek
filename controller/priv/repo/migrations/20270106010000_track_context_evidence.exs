# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.TrackContextEvidence do
  use Ecto.Migration

  def change do
    create table(:output_context_evidence, primary_key: false) do
      add :stream_id, references(:result_streams, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :key, :string, primary_key: true
      add :generation, :integer, null: false
      add :schema_fingerprint, :string, null: false
      add :observation_id, :binary_id, null: false
      add :sequence, :bigint, null: false
      add :source_at, :utc_datetime_usec, null: false
      add :value, :string
      add :expires_at, :utc_datetime_usec
      add :version, :bigint, null: false
      add :material_revision, :bigint, null: false
    end

    create constraint(:output_context_evidence, :context_validity_pair,
             check:
               "(value IS NULL) = (expires_at IS NULL) AND (expires_at IS NULL OR expires_at > source_at)"
           )

    create index(:output_context_evidence, [:expires_at, :stream_id],
             where: "expires_at IS NOT NULL"
           )

    create table(:output_context_transitions) do
      add :stream_id, references(:result_streams, type: :binary_id, on_delete: :delete_all),
        null: false

      add :key, :string, null: false
      add :generation, :integer, null: false
      add :schema_fingerprint, :string, null: false
      add :observation_id, :binary_id, null: false
      add :version, :bigint, null: false
      add :material_revision, :bigint, null: false
      add :kind, :string, null: false
      add :previous_value, :string
      add :value, :string
      add :effective_at, :utc_datetime_usec, null: false
      add :recorded_at, :utc_datetime_usec, null: false
    end

    create unique_index(
             :output_context_transitions,
             [:stream_id, :key, :generation, :version, :kind],
             name: :context_transition_identity
           )
  end
end
