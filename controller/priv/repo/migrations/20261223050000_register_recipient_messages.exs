# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RegisterRecipientMessages do
  use Ecto.Migration

  def up do
    alter table(:occurrences) do
      add :projection, :map
    end

    # Keep the legacy registration function intact. A named message carries
    # a pinned projection and can never be converted to or from a legacy row.
    execute "DROP TRIGGER register_notification_message ON occurrences"

    execute """
    CREATE TRIGGER register_notification_message
    BEFORE INSERT OR UPDATE OF id,monitoring_incident_id,obligation_id,message_version ON occurrences
    FOR EACH ROW WHEN (NEW.projection IS NULL) EXECUTE FUNCTION mondek_register_message()
    """

    execute """
    CREATE FUNCTION mondek_named_message() RETURNS trigger LANGUAGE plpgsql AS $$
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
             AND (previous.transport_expires_at IS NULL OR NULLIF(p->>'reviewer','') IS NULL
              OR NEW.transport_expires_at IS DISTINCT FROM previous.transport_expires_at))
        THEN RAISE EXCEPTION 'unsafe named successor'; END IF;
      END IF;
      RETURN NEW;
    END $$
    """

    execute """
    CREATE TRIGGER register_named_message BEFORE INSERT OR UPDATE OF projection,id,obligation_id,
      message_version,payload,destination,kind,incident_id,condition_incident_id,monitoring_incident_id,condition_fact_id
      ON occurrences FOR EACH ROW EXECUTE FUNCTION mondek_named_message()
    """
  end

  def down do
    execute "DO $$ BEGIN IF EXISTS(SELECT FROM occurrences WHERE projection IS NOT NULL) THEN RAISE EXCEPTION 'restore matching backup with named history'; END IF; END $$"
    execute "DROP TRIGGER register_named_message ON occurrences"
    execute "DROP FUNCTION mondek_named_message()"
    execute "DROP TRIGGER register_notification_message ON occurrences"

    execute """
    CREATE TRIGGER register_notification_message
    BEFORE INSERT OR UPDATE OF id,monitoring_incident_id,obligation_id,message_version ON occurrences
    FOR EACH ROW EXECUTE FUNCTION mondek_register_message()
    """

    alter table(:occurrences), do: remove(:projection)
  end
end
