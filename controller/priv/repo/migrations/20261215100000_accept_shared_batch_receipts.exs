# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AcceptSharedBatchReceipts do
  use Ecto.Migration

  def up do
    execute """
    CREATE FUNCTION mondek_condition_receipt(uuid) RETURNS boolean
    LANGUAGE sql STABLE STRICT AS $$
      SELECT EXISTS (
        SELECT 1 FROM attempts WHERE occurrence_id = $1 AND status = 'accepted'
      ) OR EXISTS (
        SELECT 1
        FROM correlation_reservations r
        JOIN correlation_batches b ON b.id = r.batch_id
        JOIN correlation_attempts a ON a.batch_id = b.id
        JOIN occurrences o ON o.id = r.occurrence_id
        WHERE r.occurrence_id = $1 AND r.status = 'accepted'
          AND b.status = 'accepted' AND a.kind = 'failure' AND a.status = 'accepted'
          AND mondek_recipient(b.destination, b.payload) = mondek_recipient(o.destination, o.payload)
          AND b.payload->'members' @> jsonb_build_array(jsonb_build_object('occurrence_id', o.id))
      )
    $$
    """

    execute """
    CREATE OR REPLACE FUNCTION mondek_immutable_condition_fact() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'UPDATE' AND (
        (NEW.condition_incident_id, NEW.kind, NEW.key, NEW.label, NEW.opened_at,
         NEW.opening_observation_id, NEW.opening_incident_id) IS DISTINCT FROM
        (OLD.condition_incident_id, OLD.kind, OLD.key, OLD.label, OLD.opened_at,
         OLD.opening_observation_id, OLD.opening_incident_id)
        OR (OLD.ended_at IS NOT NULL AND
            (NEW.ended_at, NEW.end_reason) IS DISTINCT FROM (OLD.ended_at, OLD.end_reason))
        OR (OLD.covered_by_occurrence_id IS NOT NULL AND
            (NEW.covered_by_occurrence_id, NEW.covered_at) IS DISTINCT FROM
            (OLD.covered_by_occurrence_id, OLD.covered_at))
      ) THEN
        RAISE EXCEPTION 'condition fact identity, ended lifetimes and accepted coverage are immutable';
      END IF;

      IF NEW.covered_by_occurrence_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM occurrences o
        WHERE o.id = NEW.covered_by_occurrence_id AND o.covered_warn_fact_id = NEW.id
          AND o.condition_incident_id = NEW.condition_incident_id AND mondek_condition_receipt(o.id)
      ) THEN
        RAISE EXCEPTION 'accepted coverage must reference this exact warning lifetime';
      END IF;

      IF NOT EXISTS (SELECT 1 FROM incidents WHERE id = NEW.opening_incident_id
                     AND condition_incident_id = NEW.condition_incident_id) THEN
        RAISE EXCEPTION 'fact opening evidence must belong to this condition';
      END IF;
      RETURN NEW;
    END $$
    """
  end
end
