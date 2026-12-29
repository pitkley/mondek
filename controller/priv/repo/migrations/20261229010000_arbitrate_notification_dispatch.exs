# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ArbitrateNotificationDispatch do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_claims (
      obligation_id uuid PRIMARY KEY REFERENCES notification_obligations ON DELETE CASCADE,
      occurrence_id uuid NOT NULL REFERENCES occurrences ON DELETE CASCADE,
      version bigint NOT NULL, epoch bigint NOT NULL, token uuid NOT NULL,
      kind text NOT NULL CHECK(kind IN ('native','direct','case','reservation','burst')),
      claimant uuid NOT NULL
    )
    """

    execute "CREATE INDEX notification_claim_owner ON notification_claims(kind,claimant)"
    execute "CREATE INDEX notification_claim_token ON notification_claims(token)"
    # A started attempt is the fence. Existing native retry/lease checks still
    # govern renewal. A late receipt can only release its own attempt token.
    execute """
    CREATE FUNCTION mondek_attempt_claim() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status='started' THEN
        INSERT INTO notification_claims
        SELECT o.obligation_id,o.id,o.message_version,coalesce(c.epoch,1),NEW.id,
               CASE WHEN o.projection IS NULL THEN 'native' ELSE 'direct' END,NEW.id
        FROM occurrences o LEFT JOIN correlation_credits c ON c.occurrence_id=o.id
        WHERE o.id=NEW.occurrence_id AND o.monitoring_incident_id IS NULL
        ON CONFLICT(obligation_id) DO UPDATE SET
          token=excluded.token,claimant=excluded.claimant,kind=excluded.kind,
          occurrence_id=excluded.occurrence_id,version=excluded.version,epoch=excluded.epoch
        WHERE notification_claims.kind NOT IN ('burst','reservation');
        IF NOT FOUND AND EXISTS(SELECT FROM occurrences WHERE id=NEW.occurrence_id AND monitoring_incident_id IS NULL)
        THEN RAISE EXCEPTION 'notification obligation already reserved'; END IF;
      ELSE
        DELETE FROM notification_claims WHERE obligation_id=(SELECT obligation_id FROM occurrences WHERE id=NEW.occurrence_id)
          AND token=NEW.id;
      END IF;
      RETURN NEW;
    END $$
    """

    execute "CREATE TRIGGER claim_attempt AFTER INSERT OR UPDATE OF status ON attempts FOR EACH ROW EXECUTE FUNCTION mondek_attempt_claim()"

    execute """
    CREATE FUNCTION mondek_reservation_claim() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status='reserved' THEN
        INSERT INTO notification_claims
        SELECT obligation_id,id,message_version,NEW.epoch,NEW.batch_id,'reservation',NEW.batch_id
        FROM occurrences WHERE id=NEW.occurrence_id AND monitoring_incident_id IS NULL;
      ELSE
        DELETE FROM notification_claims WHERE claimant=NEW.batch_id AND kind='reservation'
          AND occurrence_id=NEW.occurrence_id AND epoch=NEW.epoch;
      END IF;
      RETURN NEW;
    END $$
    """

    execute "CREATE TRIGGER claim_reservation AFTER INSERT OR UPDATE OF status ON correlation_reservations FOR EACH ROW EXECUTE FUNCTION mondek_reservation_claim()"

    # Receipt recording can outlive the opening, including for peers whose
    # occurrence id is absent from the leader job. Keep retention in sync.
    execute """
    CREATE VIEW notification_pending_receipts AS
    WITH pending AS (
      SELECT args->'receipt' AS receipt FROM oban_jobs
      WHERE state IN ('available','scheduled','executing','retryable')
        AND worker IN ('Mondek.RoutedNotificationWorker','Mondek.NotificationCaseProbe')
        AND args ? 'receipt'
    )
    SELECT (receipt->>'attempt')::uuid AS attempt_id FROM pending WHERE receipt ? 'attempt'
    UNION ALL
    SELECT m.attempt_id FROM pending p LEFT JOIN notification_envelope_members m
      ON m.envelope_id=(p.receipt->>'group')::uuid WHERE p.receipt ? 'group'
    """

    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT FROM notification_pending_receipts p LEFT JOIN attempts a ON a.id=p.attempt_id
        WHERE a.id IS NULL
      ) THEN
        RAISE EXCEPTION 'pending notification receipt lacks attempt evidence';
      END IF;
      IF EXISTS (
        SELECT FROM correlation_reservations r
        JOIN occurrences o ON o.id=r.occurrence_id
        LEFT JOIN correlation_credits c ON c.occurrence_id=r.occurrence_id
        WHERE r.status='reserved' AND o.monitoring_incident_id IS NULL
          AND (c.epoch IS DISTINCT FROM r.epoch OR c.spent >= c."limit")
      ) THEN
        RAISE EXCEPTION 'invalid reserved notification budget at upgrade';
      END IF;
    END $$
    """

    # Do this inside the claims transaction. A repaired receipt must be
    # reconsidered in full when startup retries the backfill.
    execute(fn -> Mondek.Upgrade.GroupReceipts.check!() end)

    execute """
    INSERT INTO notification_claims
      SELECT o.obligation_id,o.id,o.message_version,r.epoch,r.batch_id,'reservation',r.batch_id
      FROM correlation_reservations r JOIN occurrences o ON o.id=r.occurrence_id
      WHERE r.status='reserved' AND o.monitoring_incident_id IS NULL
    """

    # Abandoned attempts can remain started. Only the newest admission of
    # each delivering occurrence and explicitly pending receipts still own
    # work. UNION deduplicates the same attempt, never distinct owners.
    # A primary key collision must roll back this entire migration.
    execute """
    INSERT INTO notification_claims
      WITH active AS (
        (SELECT DISTINCT ON (a.occurrence_id) a.id FROM attempts a
         JOIN occurrences o ON o.id=a.occurrence_id
         WHERE o.status='delivering' AND a.status='started' AND o.monitoring_incident_id IS NULL
         ORDER BY a.occurrence_id,a.started_at DESC,a.id)
        UNION SELECT attempt_id FROM notification_pending_receipts
      )
      SELECT o.obligation_id,o.id,o.message_version,
        coalesce(c.epoch, CASE WHEN n.legacy_uncredited THEN 1 END),a.id,
        CASE WHEN m.envelope_id IS NOT NULL THEN 'case' WHEN o.projection IS NULL THEN 'native' ELSE 'direct' END,
        coalesce(m.envelope_id,a.id)
      FROM active JOIN attempts a ON a.id=active.id JOIN occurrences o ON o.id=a.occurrence_id
      JOIN notification_obligations n ON n.id=o.obligation_id
      -- Replacement moves the credit but the receipt still names its original
      -- attempt. Multiple credits collide on the claim key. A missing credit
      -- fails the epoch NOT NULL constraint unless explicitly uncredited.
      LEFT JOIN LATERAL (
        SELECT cr.epoch FROM occurrences v JOIN correlation_credits cr ON cr.occurrence_id=v.id
        WHERE v.obligation_id=o.obligation_id
      ) c ON true
      LEFT JOIN notification_envelope_members m ON m.attempt_id=a.id
      WHERE a.status='started' AND o.monitoring_incident_id IS NULL
    """

    execute """
    ALTER TABLE notification_windows ADD COLUMN closer_job bigint, ADD COLUMN queued_generation bigint,
      ADD COLUMN contention_us bigint NOT NULL DEFAULT 0, ADD COLUMN contention_generation bigint, ADD COLUMN repair_done boolean NOT NULL DEFAULT false, ADD COLUMN degraded boolean NOT NULL DEFAULT false
    """

    execute """
    ALTER TABLE notification_window_members ADD COLUMN busy_count integer NOT NULL DEFAULT 0,
      ADD COLUMN busy_generation bigint, ADD COLUMN release_pending boolean NOT NULL DEFAULT false,
      ADD COLUMN frozen boolean NOT NULL DEFAULT false, ADD COLUMN case_taken boolean NOT NULL DEFAULT false
    """

    execute "CREATE INDEX sealed_notification_repair ON notification_windows(id) WHERE state='sealed' AND NOT repair_done"

    execute """
    CREATE TABLE notification_bursts (
      id uuid PRIMARY KEY REFERENCES notification_windows,
      generation bigint NOT NULL, attempt_id uuid NOT NULL UNIQUE,
      job_id bigint NOT NULL, body bytea NOT NULL CHECK(octet_length(body)<=262144),
      digest bytea NOT NULL, admitted_at timestamptz NOT NULL,
      receipt text CHECK(receipt IN ('accepted','failed')), settled_at timestamptz
    )
    """

    execute """
    CREATE TABLE notification_burst_links (
      burst_id uuid NOT NULL REFERENCES notification_bursts ON DELETE CASCADE,
      position integer NOT NULL, attempt_id uuid NOT NULL UNIQUE REFERENCES attempts ON DELETE CASCADE,
      PRIMARY KEY(burst_id,position)
    )
    """
  end

  def down do
    execute "DROP VIEW notification_pending_receipts"
    execute "DROP TABLE notification_burst_links,notification_bursts"
    execute "DROP INDEX sealed_notification_repair"

    execute "ALTER TABLE notification_window_members DROP COLUMN busy_count,DROP COLUMN busy_generation,DROP COLUMN release_pending,DROP COLUMN frozen,DROP COLUMN case_taken"

    execute "ALTER TABLE notification_windows DROP COLUMN closer_job,DROP COLUMN queued_generation,DROP COLUMN contention_us,DROP COLUMN contention_generation,DROP COLUMN repair_done,DROP COLUMN degraded"

    execute "DROP TRIGGER claim_reservation ON correlation_reservations"
    execute "DROP TRIGGER claim_attempt ON attempts"
    execute "DROP FUNCTION mondek_attempt_claim(),mondek_reservation_claim()"
    execute "DROP TABLE notification_claims"
  end
end
