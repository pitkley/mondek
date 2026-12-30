# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.PinChoiceEligibility do
  use Ecto.Migration

  def up do
    alter table(:notification_choice_claims) do
      add :eligible_at, :utc_datetime_usec
    end

    execute """
    CREATE INDEX notification_individual_attention ON notification_decision_work
      (owner_id,(evidence->>'incident_id'),(evidence->>'revision')) WHERE kind='individual'
    """

    register("""
      NEW.incident_id=owner AND p->>'purpose'='failure'
      AND p->>'refresh_of'=previous.id::text AND p->>'event'<>previous.projection->>'event'
      AND p->>'choice_id'=previous.projection->>'choice_id'
      AND p->>'revision'=previous.projection->>'revision'
      AND NEW.attention_revision>previous.attention_revision
      AND EXISTS(SELECT FROM notification_choice_obligations o
        JOIN notification_selections d ON d.id=o.selection_id
        JOIN notification_choice_scopes s ON s.id=d.scope_id
        JOIN incidents i ON i.id=s.episode
        JOIN notification_decision_work w ON w.event_id=(p->>'event')::uuid
        WHERE o.obligation_id=previous.obligation_id AND o.selection_id::text=p->>'choice_id'
          AND o.recipient=p->>'recipient' AND o.destination=p->>'destination'
          AND w.owner_id=i.stream_id AND s.kind='individual' AND i.id=owner AND i.status='open'
          AND i.attention_revision=NEW.attention_revision AND w.kind='individual'
          AND w.evidence->>'incident_id'=owner::text
          AND w.evidence->>'revision'=NEW.attention_revision::text
          AND w.evidence->'facts' @> jsonb_build_array(jsonb_build_object('id',p->>'fact')))
      AND NOT EXISTS(SELECT FROM attempts a JOIN occurrences o ON a.occurrence_id=o.id
        WHERE o.obligation_id=previous.obligation_id AND (a.status='accepted' OR
          (a.status='started' AND a.started_at>clock_timestamp()-interval '60 seconds')))
    """)
  end

  def down do
    register("FALSE")
    execute "DROP INDEX notification_individual_attention"

    alter table(:notification_choice_claims) do
      remove :eligible_at
    end
  end

  # Preserve the existing shared-condition refresh and immutable message checks.
  defp register(individual) do
    refresh = """
      NEW.condition_incident_id=owner AND p->>'purpose'='failure'
      AND p->>'refresh_of'=previous.id::text AND p->>'event'<>previous.projection->>'event'
      AND p->>'cycle'=previous.projection->>'cycle' AND p->>'fact'=NEW.condition_fact_id::text
      AND EXISTS(SELECT FROM notification_condition_heads h JOIN notification_decision_work w USING(event_id)
        WHERE h.owner_id=owner AND h.event_id::text=p->>'event'
          AND h.cycles->>(p->>'recipient')=p->>'cycle'
          AND w.evidence->'facts' @> jsonb_build_array(jsonb_build_object('id',p->>'fact')))
      AND NOT EXISTS(SELECT FROM attempts a JOIN occurrences o ON a.occurrence_id=o.id
        WHERE o.obligation_id=previous.obligation_id AND (a.status='accepted' OR
          (a.status='started' AND a.started_at>clock_timestamp()-interval '60 seconds')))
    """

    refresh = "(#{refresh}) OR (#{individual})"

    execute """
    CREATE OR REPLACE FUNCTION mondek_named_message() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      p jsonb := NEW.projection;
      endpoint text := mondek_recipient(NEW.destination,NEW.payload);
      previous occurrences;
      owner uuid := coalesce(NEW.condition_incident_id,NEW.monitoring_incident_id,NEW.incident_id);
    BEGIN
      IF TG_OP='UPDATE' THEN
        IF NEW.projection IS DISTINCT FROM OLD.projection OR (OLD.projection IS NOT NULL AND
          (NEW.id,NEW.obligation_id,NEW.message_version,NEW.payload,NEW.destination,NEW.kind,
           NEW.incident_id,NEW.condition_incident_id,NEW.monitoring_incident_id,NEW.condition_fact_id)
          IS DISTINCT FROM
          (OLD.id,OLD.obligation_id,OLD.message_version,OLD.payload,OLD.destination,OLD.kind,
           OLD.incident_id,OLD.condition_incident_id,OLD.monitoring_incident_id,OLD.condition_fact_id))
        THEN RAISE EXCEPTION 'immutable recipient projection'; END IF;
        RETURN NEW;
      END IF;
      IF p IS NULL THEN RETURN NEW; END IF;
      IF p->>'recipient' IN ('','default') OR p->>'endpoint' IS DISTINCT FROM endpoint THEN
        RAISE EXCEPTION 'invalid named receiver';
      END IF;
      IF NEW.message_version=1 THEN
        NEW.obligation_id := NEW.id;
        INSERT INTO notification_obligations
          (id,legacy_uncredited,owner_kind,owner_id,evidence_key,recipient,destination_identity,purpose,boundary)
        VALUES(NEW.id,false,p->>'owner_kind',owner,p->>'key',p->>'recipient',endpoint,p->>'purpose',p->>'boundary');
      ELSE
        SELECT o.* INTO previous FROM occurrences o
        JOIN notification_obligations n ON o.obligation_id=n.id
        WHERE n.id=NEW.obligation_id AND o.message_version=NEW.message_version-1
          AND n.owner_id=owner AND n.owner_kind=p->>'owner_kind' AND n.recipient=p->>'recipient'
          AND n.destination_identity=endpoint AND n.evidence_key=p->>'key' AND n.purpose=p->>'purpose'
        FOR UPDATE OF o;
        IF NOT FOUND OR previous.status <> 'superseded' OR previous.projection IS NULL
          OR NEW.condition_fact_id IS DISTINCT FROM previous.condition_fact_id
          OR EXISTS(SELECT FROM correlation_reservations WHERE occurrence_id=previous.id AND status='reserved')
          OR (EXISTS(SELECT FROM attempts WHERE occurrence_id=previous.id)
             AND (NEW.transport_expires_at IS DISTINCT FROM previous.transport_expires_at
              OR ((previous.transport_expires_at IS NULL OR NULLIF(p->>'reviewer','') IS NULL)
                  AND (#{refresh}) IS NOT TRUE)))
        THEN RAISE EXCEPTION 'unsafe named successor'; END IF;
      END IF;
      RETURN NEW;
    END $$
    """
  end
end
