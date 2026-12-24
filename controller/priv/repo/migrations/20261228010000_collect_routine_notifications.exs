# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.CollectRoutineNotifications do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_windows (
      id uuid PRIMARY KEY, partition_key bytea NOT NULL, definition jsonb NOT NULL,
      closes_at timestamptz NOT NULL, generation bigint NOT NULL DEFAULT 1,
      state text NOT NULL CHECK(state IN ('open','sealed','empty'))
    )
    """

    execute "CREATE UNIQUE INDEX one_collecting_window ON notification_windows(partition_key) WHERE state='open'"

    execute "CREATE INDEX collection_windows_by_key ON notification_windows(partition_key,id) WHERE state <> 'empty'"

    execute "CREATE INDEX notification_window_due ON notification_windows(closes_at) WHERE state='open'"

    execute """
    CREATE TABLE notification_window_members (
      occurrence_id uuid PRIMARY KEY REFERENCES occurrences ON DELETE CASCADE,
      obligation_id uuid NOT NULL REFERENCES notification_obligations ON DELETE CASCADE,
      incident_id uuid NOT NULL REFERENCES incidents ON DELETE CASCADE,
      recipient text NOT NULL, endpoint text NOT NULL,
      attention_revision bigint NOT NULL, version bigint NOT NULL, epoch bigint NOT NULL,
      partition_key bytea NOT NULL, definition jsonb NOT NULL,
      job_id bigint NOT NULL, window_id uuid REFERENCES notification_windows,
      first_at timestamptz NOT NULL, deadline timestamptz NOT NULL,
      due_at timestamptz, estimated_bytes integer NOT NULL,
      state text NOT NULL CHECK(state IN ('candidate','waiting','direct','held','ended','blocked')),
      CHECK (state <> 'waiting' OR window_id IS NOT NULL),
      CHECK (deadline >= first_at)
    )
    """

    execute "CREATE UNIQUE INDEX one_waiting_obligation ON notification_window_members(obligation_id) WHERE state IN ('candidate','waiting')"

    execute "CREATE INDEX notification_window_membership ON notification_window_members(window_id,state)"

    execute "CREATE INDEX notification_window_interval ON notification_window_members(incident_id,recipient,endpoint,attention_revision DESC)"

    execute "CREATE INDEX collection_partition_page ON notification_window_members(partition_key,first_at,obligation_id) WHERE due_at IS NOT NULL"

    execute "CREATE INDEX collection_active_members ON notification_window_members(occurrence_id) WHERE due_at IS NOT NULL"

    execute "CREATE INDEX notification_collection_due ON notification_window_members(due_at,partition_key) WHERE due_at IS NOT NULL"

    execute """
    ALTER TABLE occurrences ADD COLUMN collection_revision bigint,
      ADD COLUMN collection_dirty boolean NOT NULL DEFAULT false
    """

    execute "CREATE INDEX notification_collection_dirty ON occurrences(id) WHERE collection_dirty"

    execute """
    CREATE FUNCTION mondek_dirty_collection() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      NEW.collection_revision := OLD.collection_revision + 1;
      NEW.collection_dirty := true;
      PERFORM pg_notify('public.oban_mondek_due','{}');
      RETURN NEW;
    END $$
    """

    execute """
    CREATE TRIGGER dirty_collection BEFORE UPDATE OF status,gate_revision ON occurrences
      FOR EACH ROW WHEN (OLD.collection_revision IS NOT NULL AND
        (OLD.gate_revision IS DISTINCT FROM NEW.gate_revision OR OLD.status IS DISTINCT FROM NEW.status))
      EXECUTE FUNCTION mondek_dirty_collection()
    """

    execute """
    CREATE TABLE notification_collection_changes (
      id bigserial PRIMARY KEY, recipient text, cursor_id uuid,
      changed_at timestamptz NOT NULL DEFAULT clock_timestamp()
    )
    """

    execute """
    CREATE FUNCTION mondek_collection_change() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF EXISTS(SELECT FROM notification_window_members WHERE due_at IS NOT NULL) THEN
        INSERT INTO notification_collection_changes(recipient)
        VALUES (CASE WHEN TG_TABLE_NAME='notification_restrictions'
          THEN coalesce(to_jsonb(NEW)->>'recipient',to_jsonb(OLD)->>'recipient') END);
        PERFORM pg_notify('public.oban_mondek_due','{}');
      END IF;
      RETURN NULL;
    END $$
    """

    for table <- ~w(maintenance_windows notification_restrictions) do
      execute "CREATE TRIGGER wake_collection AFTER INSERT OR UPDATE OR DELETE ON #{table} FOR EACH ROW EXECUTE FUNCTION mondek_collection_change()"
    end
  end

  def down do
    for table <- ~w(maintenance_windows notification_restrictions),
        do: execute("DROP TRIGGER wake_collection ON #{table}")

    execute "DROP FUNCTION mondek_collection_change()"
    execute "DROP TABLE notification_collection_changes"
    execute "DROP TRIGGER dirty_collection ON occurrences"
    execute "DROP FUNCTION mondek_dirty_collection()"

    execute "ALTER TABLE occurrences DROP COLUMN collection_dirty, DROP COLUMN collection_revision"

    execute "DROP TABLE notification_window_members"
    execute "DROP TABLE notification_windows"
  end
end
