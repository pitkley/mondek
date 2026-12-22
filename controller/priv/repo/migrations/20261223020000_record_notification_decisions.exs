# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordNotificationDecisions do
  use Ecto.Migration

  def up do
    # Nothing is inferred for historical events. Only transactions which saw
    # a comparison policy create work. The native event controls retention.
    execute """
    CREATE TABLE notification_decision_work (
      event_id uuid PRIMARY KEY REFERENCES notification_events ON DELETE CASCADE,
      kind text NOT NULL, owner_id uuid NOT NULL,
      policy_revision bigint NOT NULL REFERENCES notification_policy_snapshots,
      evidence jsonb NOT NULL,
      generation bigint NOT NULL DEFAULT 0,
      due_at timestamptz, dirty_at timestamptz NOT NULL DEFAULT clock_timestamp(),
      lease uuid, job_id bigint, signature bytea, evaluated_at timestamptz
    )
    """

    create index(:notification_decision_work, [:due_at, :event_id], where: "due_at IS NOT NULL")

    create index(:notification_decision_work, [:kind, :owner_id, :event_id],
             where: "due_at IS NOT NULL"
           )

    create index(:notification_decision_work, [:event_id],
             where: "due_at IS NOT NULL",
             name: :notification_live_comparisons
           )

    execute """
    CREATE TABLE notification_decisions (
      id bigserial PRIMARY KEY,
      event_id uuid NOT NULL REFERENCES notification_decision_work ON DELETE CASCADE,
      generation bigint NOT NULL, recipient text NOT NULL,
      checked_revision bigint NOT NULL REFERENCES notification_policy_snapshots,
      actions jsonb NOT NULL, gates jsonb NOT NULL, next_due_at timestamptz,
      evaluated_at timestamptz NOT NULL, active boolean NOT NULL DEFAULT true,
      UNIQUE(event_id,recipient,generation)
    )
    """

    create unique_index(:notification_decisions, [:event_id, :recipient],
             where: "active",
             name: :one_active_notification_decision
           )

    execute """
    CREATE TABLE notification_decision_facts (
      decision_id bigint REFERENCES notification_decisions ON DELETE CASCADE,
      fact_id bigint REFERENCES notification_event_facts ON DELETE CASCADE,
      PRIMARY KEY (decision_id,fact_id)
    )
    """

    create index(:notification_decision_facts, [:fact_id])
    # Projection only. Neither an occurrence nor a delivery credit.
    execute """
    CREATE TABLE notification_intentions (
      event_id uuid REFERENCES notification_decision_work ON DELETE CASCADE,
      recipient text, endpoint jsonb, purpose text,
      PRIMARY KEY(event_id,recipient,endpoint,purpose)
    )
    """

    execute """
    CREATE TABLE notification_decision_signals (
      kind text, owner_id uuid, cursor_id uuid,
      inserted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
      PRIMARY KEY(kind,owner_id)
    )
    """

    execute """
    CREATE FUNCTION mondek_dirty_decisions() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE
      domain text := TG_ARGV[0];
      owner uuid;
    BEGIN
      IF domain='stream' THEN
        domain := 'individual';
        owner := NEW.id;
      ELSIF domain='all' THEN
        owner := '00000000-0000-0000-0000-000000000000';
      ELSIF domain='individual' THEN
        IF NEW.condition_incident_id IS NOT NULL THEN
          domain := 'condition';
          owner := NEW.condition_incident_id;
        ELSE
          owner := NEW.stream_id;
        END IF;
      ELSE
        owner := NEW.id;
      END IF;
      IF EXISTS (SELECT FROM notification_decision_work w WHERE w.due_at IS NOT NULL
                 AND (domain='all' OR (w.kind,w.owner_id)=(domain,owner))) THEN
        INSERT INTO notification_decision_signals(kind,owner_id) VALUES (domain,owner)
        ON CONFLICT(kind,owner_id) DO UPDATE SET cursor_id=NULL;
        PERFORM pg_notify('public.oban_mondek_due','{}');
      END IF;
      RETURN NULL;
    END $$
    """

    for {table, kind, extra} <- [
          {"incidents", "individual", ""},
          {"condition_incidents", "condition", ", support_fingerprint"},
          {"monitoring_incidents", "monitoring", ", active_gap_ids"}
        ] do
      execute """
      CREATE TRIGGER dirty_decisions AFTER UPDATE OF acknowledgement_revision,status,attention_revision#{extra} ON #{table}
      FOR EACH ROW EXECUTE FUNCTION mondek_dirty_decisions('#{kind}')
      """
    end

    execute """
    CREATE TRIGGER dirty_decisions AFTER UPDATE OF flap_delivery,retired_at ON result_streams
    FOR EACH ROW WHEN (OLD.retired_at IS DISTINCT FROM NEW.retired_at OR
      OLD.flap_delivery->>'deferred_event_id' IS DISTINCT FROM NEW.flap_delivery->>'deferred_event_id')
    EXECUTE FUNCTION mondek_dirty_decisions('stream')
    """

    for table <- ~w(maintenance_windows correlation_acknowledgements notification_activation) do
      execute """
      CREATE TRIGGER dirty_decisions AFTER INSERT OR UPDATE ON #{table}
      FOR EACH STATEMENT EXECUTE FUNCTION mondek_dirty_decisions('all')
      """
    end
  end
end
