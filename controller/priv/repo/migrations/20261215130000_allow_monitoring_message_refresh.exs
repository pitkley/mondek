# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AllowMonitoringMessageRefresh do
  use Ecto.Migration

  def up do
    # Keep the shared-fact fences. A monitoring successor additionally needs
    # the same owner and revision and a provable original batch.
    execute """
    CREATE OR REPLACE FUNCTION mondek_register_message() RETURNS trigger LANGUAGE plpgsql AS $$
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
           OR NEW.monitoring_incident_id IS DISTINCT FROM previous.monitoring_incident_id
           OR (NEW.condition_fact_id IS NULL AND (
                NEW.monitoring_incident_id IS NULL OR NEW.kind <> 'firing' OR previous.kind <> 'firing'
                OR NEW.attention_revision <> previous.attention_revision
                OR NOT EXISTS (SELECT FROM monitoring_notice_members m
                               WHERE m.occurrence_id=previous.id AND m.position IS NOT NULL)))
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
  end
end
