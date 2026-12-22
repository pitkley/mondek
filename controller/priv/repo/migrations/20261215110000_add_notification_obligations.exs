# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AddNotificationObligations do
  use Ecto.Migration

  def up do
    alter table(:occurrences) do
      add :obligation_id, :uuid
      add :message_version, :integer, null: false, default: 1
    end

    # The root reference is deferred because the trigger registers the message
    # before the occurrence insert. Retention deletes the entire owner scope.
    execute """
    CREATE TABLE notification_obligations (
      id uuid PRIMARY KEY REFERENCES occurrences(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
      owner_kind text NOT NULL,
      owner_id uuid NOT NULL,
      evidence_key text NOT NULL,
      recipient text NOT NULL DEFAULT 'default',
      destination_identity text NOT NULL,
      purpose text NOT NULL,
      boundary text,
      legacy_uncredited boolean NOT NULL,
      UNIQUE(owner_kind, owner_id, evidence_key, recipient, destination_identity, purpose)
    )
    """

    execute """
    ALTER TABLE occurrences ADD CONSTRAINT occurrences_obligation_fk
      FOREIGN KEY (obligation_id) REFERENCES notification_obligations(id) DEFERRABLE INITIALLY DEFERRED
    """

    create unique_index(:occurrences, [:obligation_id, :message_version])
    create index(:occurrences, [:id], name: :unversioned_messages, where: "obligation_id IS NULL")

    execute """
    CREATE FUNCTION mondek_immutable_obligation() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'notification obligation identity is immutable';
    END $$
    """

    execute """
    CREATE TRIGGER immutable_obligation BEFORE UPDATE ON notification_obligations
    FOR EACH ROW EXECUTE FUNCTION mondek_immutable_obligation()
    """

    execute """
    CREATE FUNCTION mondek_register_message() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      previous occurrences;
      endpoint text := mondek_recipient(NEW.destination, NEW.payload);
      flap jsonb := NEW.payload->'flapping';
    BEGIN
      IF TG_OP = 'UPDATE' AND OLD.obligation_id IS NOT NULL THEN
        IF (NEW.id, NEW.monitoring_incident_id, NEW.obligation_id, NEW.message_version)
           IS DISTINCT FROM (OLD.id, OLD.monitoring_incident_id, OLD.obligation_id, OLD.message_version) THEN
          RAISE EXCEPTION 'notification message identity is immutable';
        END IF;
        RETURN NEW;
      END IF;

      IF NEW.message_version = 1 THEN
        NEW.obligation_id := NEW.id;
        INSERT INTO notification_obligations
          (id, legacy_uncredited, owner_kind, owner_id, evidence_key, destination_identity, purpose, boundary)
        VALUES (
          NEW.id, TG_OP = 'UPDATE' AND NOT EXISTS (SELECT FROM correlation_credits WHERE occurrence_id = NEW.id),
          CASE WHEN NEW.condition_incident_id IS NOT NULL THEN 'condition'
               WHEN NEW.monitoring_incident_id IS NOT NULL THEN 'monitoring' ELSE 'individual' END,
          coalesce(NEW.condition_incident_id, NEW.monitoring_incident_id, NEW.incident_id),
          CASE WHEN NEW.condition_incident_id IS NOT NULL THEN coalesce(NEW.condition_fact_id::text, 'closure')
               WHEN NEW.kind IN ('flapping_started','flapping_ended') THEN
                 NEW.attention_revision::text || '/' || coalesce(flap->>'episode_id', NEW.id::text)
               ELSE NEW.attention_revision::text END,
          endpoint,
          CASE NEW.kind WHEN 'firing' THEN 'failure' WHEN 'resolved' THEN 'closure'
               WHEN 'flapping_recovery' THEN 'temporary_recovery'
               WHEN 'flapping_started' THEN 'flap_start' WHEN 'flapping_ended' THEN 'flap_end'
               ELSE NEW.kind END,
          CASE flap->>'event' WHEN 'started' THEN 'flap_start' WHEN 'ended' THEN 'flap_end' END
        );
      ELSE
        SELECT o.* INTO previous FROM notification_obligations n
          JOIN occurrences o ON o.obligation_id = n.id AND o.message_version = NEW.message_version - 1
          WHERE n.id = NEW.obligation_id AND n.destination_identity = endpoint
          FOR UPDATE OF o;
        IF NOT FOUND OR previous.status <> 'superseded'
           OR NEW.condition_fact_id IS NULL
           OR NEW.condition_fact_id IS DISTINCT FROM previous.condition_fact_id
           OR NEW.condition_incident_id IS DISTINCT FROM previous.condition_incident_id
           OR NEW.covered_warn_fact_id IS DISTINCT FROM previous.covered_warn_fact_id
           OR NEW.message_version < 2
           OR EXISTS (SELECT FROM attempts WHERE occurrence_id = previous.id)
           OR EXISTS (SELECT FROM correlation_reservations r WHERE r.occurrence_id = previous.id
                      AND (r.status <> 'released' OR EXISTS (
                        SELECT FROM correlation_attempts a WHERE a.batch_id = r.batch_id AND a.kind = 'failure')))
        THEN
          RAISE EXCEPTION 'invalid or attempted notification replacement';
        END IF;
      END IF;
      RETURN NEW;
    END $$
    """

    execute """
    CREATE TRIGGER register_notification_message
    BEFORE INSERT OR UPDATE OF id, monitoring_incident_id, obligation_id, message_version ON occurrences
    FOR EACH ROW EXECUTE FUNCTION mondek_register_message()
    """
  end
end
