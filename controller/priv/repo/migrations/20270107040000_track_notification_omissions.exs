# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.TrackNotificationOmissions do
  use Ecto.Migration

  def up do
    alter table(:notification_choice_scopes) do
      add :impact_facts, {:array, :text}, null: false, default: []
      add :retired_at, :utc_datetime_usec
    end

    execute "ALTER TABLE notification_choice_scopes DROP CONSTRAINT notification_choice_scopes_kind_episode_partition_critical__key"

    execute """
    UPDATE notification_choice_scopes s SET impact_facts=ARRAY(
      SELECT DISTINCT c.fact FROM notification_choice_claims c
      JOIN condition_facts f ON f.id::text=c.fact AND f.kind='impact'
      WHERE c.scope_id=s.id ORDER BY c.fact
    ) WHERE s.kind='condition'
    """

    # A shared condition can collect more UUIDs than fit in a btree entry.
    # PostgreSQL's generic array_send depends on the element type. For
    # these text arrays its length-prefixed binary encoding is immutable.
    execute """
    CREATE FUNCTION notification_impact_digest(text[], text[]) RETURNS bytea
    LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
      SELECT sha256(array_send($1) || array_send($2))
    $$
    """

    execute """
    CREATE UNIQUE INDEX active_choice_scope ON notification_choice_scopes
      (kind,episode,partition,critical,notification_impact_digest(impacts,impact_facts))
      WHERE retired_at IS NULL
    """

    execute """
    CREATE TABLE notification_omissions (
      id bigserial PRIMARY KEY,
      scope_id bigint NOT NULL REFERENCES notification_choice_scopes ON DELETE CASCADE,
      selection_id bigint NOT NULL REFERENCES notification_selections ON DELETE CASCADE,
      recipient text NOT NULL, destination text NOT NULL,
      purpose text NOT NULL DEFAULT 'failure' CHECK (purpose='failure'),
      action jsonb NOT NULL,
      due_at timestamptz,
      state text NOT NULL CHECK(state IN ('waiting','expired','cancelled','settled')),
      UNIQUE(scope_id,recipient,destination,purpose)
    )
    """

    create index(:notification_omissions, [:due_at, :id],
             where: "state='waiting' AND due_at IS NOT NULL"
           )
  end

  def down do
    drop table(:notification_omissions)
    drop index(:notification_choice_scopes, [], name: :active_choice_scope)
    execute "DROP FUNCTION notification_impact_digest(text[], text[])"
    # Retain historical links while keeping lifetime-specific partitions unreachable
    # to the earlier fixture, whose live partition keys are 32 bytes.
    execute "UPDATE notification_choice_scopes SET partition=partition || int8send(id) WHERE retired_at IS NOT NULL OR cardinality(impact_facts)>0"

    execute "ALTER TABLE notification_choice_scopes ADD UNIQUE(kind,episode,partition,critical,impacts)"

    alter table(:notification_choice_scopes) do
      remove :impact_facts
      remove :retired_at
    end
  end
end
