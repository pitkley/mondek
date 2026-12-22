# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ScheduleNotificationDecisions do
  use Ecto.Migration

  def up do
    # The single-destination decision belongs to the exact message. Existing
    # occurrence status and the Oban retry deadline remain authoritative.
    alter table(:occurrences) do
      add :held_job_id, :bigint
      add :hold_reasons, {:array, :text}
      add :processed_revision, :bigint
      add :next_due_at, :utc_datetime_usec
      add :first_eligible_at, :utc_datetime_usec
    end

    execute """
    UPDATE occurrences o SET held_job_id = j.id, hold_reasons = ARRAY['legacy_hold'],
      processed_revision = (j.args->>'mondek_hold_revision')::bigint,
      next_due_at = CASE WHEN (j.args->>'mondek_hold_revision')::bigint <> o.gate_revision
        THEN clock_timestamp() AT TIME ZONE 'UTC' ELSE j.scheduled_at END
    FROM oban_jobs j
    WHERE j.worker = 'Mondek.NotificationWorker' AND j.args->>'occurrence_id' = o.id::text
      AND j.state IN ('available', 'scheduled', 'retryable', 'executing')
      AND j.args->>'mondek_hold_revision' IS NOT NULL
      AND o.status NOT IN ('delivered', 'exhausted', 'suppressed')
    """

    execute """
    UPDATE occurrences o SET first_eligible_at = a.started
    FROM (SELECT occurrence_id, min(started_at) AS started FROM attempts GROUP BY occurrence_id) a
    WHERE o.id = a.occurrence_id
    """

    create index(:occurrences, [:next_due_at, :id], where: "next_due_at IS NOT NULL")

    execute """
    CREATE FUNCTION mondek_schedule_hold() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status IN ('delivered', 'exhausted', 'suppressed') THEN
        NEW.held_job_id := NULL;
        NEW.hold_reasons := NULL;
        NEW.next_due_at := NULL;
      ELSIF NEW.held_job_id IS NOT NULL THEN
        IF NEW.processed_revision IS DISTINCT FROM NEW.gate_revision
           OR NEW.status = 'superseded' THEN
          -- Invalidated decisions are due regardless of clock skew.
          NEW.next_due_at := timestamp '0001-01-01';
        END IF;
        IF OLD.next_due_at IS DISTINCT FROM NEW.next_due_at THEN
          PERFORM pg_notify('public.oban_mondek_due', '{}');
        END IF;
      END IF;
      RETURN NEW;
    END $$
    """

    execute """
    CREATE TRIGGER mondek_schedule_hold
    BEFORE UPDATE OF gate_revision, status, next_due_at ON occurrences
    FOR EACH ROW EXECUTE FUNCTION mondek_schedule_hold()
    """
  end

  def down do
    execute "DROP TRIGGER mondek_schedule_hold ON occurrences"
    execute "DROP FUNCTION mondek_schedule_hold()"

    alter table(:occurrences) do
      remove :held_job_id
      remove :hold_reasons
      remove :processed_revision
      remove :next_due_at
      remove :first_eligible_at
    end
  end
end
