# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AddNotificationPolicy do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_policy_snapshots (
      revision bigint PRIMARY KEY CHECK (revision >= 0),
      manifest jsonb,
      endpoints jsonb NOT NULL DEFAULT '{}',
      actor text NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT clock_timestamp()
    )
    """

    execute """
    CREATE TRIGGER immutable_policy BEFORE UPDATE OR DELETE ON notification_policy_snapshots
    FOR EACH ROW EXECUTE FUNCTION mondek_immutable_obligation()
    """

    execute """
    CREATE TABLE notification_policy_pointer (
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      revision bigint NOT NULL REFERENCES notification_policy_snapshots
    )
    """

    execute "INSERT INTO notification_policy_snapshots(revision, actor) VALUES (0,'installation')"
    execute "INSERT INTO notification_policy_pointer(revision) VALUES (0)"

    execute """
    CREATE TABLE notification_endpoint_owners (
      identity text PRIMARY KEY,
      recipient text NOT NULL,
      revision bigint NOT NULL REFERENCES notification_policy_snapshots
    )
    """

    execute """
    CREATE TABLE notification_endpoint_aliases (
      identity text NOT NULL REFERENCES notification_endpoint_owners,
      destination_identity text PRIMARY KEY
    )
    """

    # Legacy rows already contain a single recipient. Explicitly exclude the
    # recipient from uniqueness so adoption cannot mint new delivery credit.
    create unique_index(
             :notification_obligations,
             [:owner_kind, :owner_id, :evidence_key, :destination_identity, :purpose],
             name: :notification_owner_endpoint_once
           )

    execute """
    CREATE TABLE notification_recipient_guards (recipient text PRIMARY KEY)
    """

    execute """
    CREATE TABLE notification_restrictions (
      request_id uuid PRIMARY KEY,
      recipient text NOT NULL REFERENCES notification_recipient_guards,
      requested_scope text NOT NULL,
      scope text NOT NULL,
      actor text NOT NULL,
      inserted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
      status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','effective','cancelled')),
      effective_at timestamptz,
      cancelled_at timestamptz,
      cancelled_by text,
      checked_revision bigint REFERENCES notification_policy_snapshots,
      CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL AND cancelled_by IS NOT NULL AND checked_revision IS NOT NULL)),
      CHECK (status <> 'effective' OR effective_at IS NOT NULL)
    )
    """

    create index(:notification_restrictions, [:recipient, :scope], where: "status <> 'cancelled'")
    create index(:notification_restrictions, [:inserted_at], where: "status = 'pending'")

    execute """
    CREATE FUNCTION mondek_policy_changed() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF to_regclass('notification_decision_signals') IS NOT NULL THEN
        INSERT INTO notification_decision_signals(kind,owner_id)
        VALUES ('all','00000000-0000-0000-0000-000000000000') ON CONFLICT(kind, owner_id) DO UPDATE SET cursor_id=NULL;
        PERFORM pg_notify('public.oban_mondek_due','{}');
      END IF;
      RETURN NULL;
    END $$
    """

    for table <- ~w(notification_policy_pointer notification_restrictions) do
      execute """
      CREATE TRIGGER notification_policy_changed AFTER INSERT OR UPDATE ON #{table}
      FOR EACH STATEMENT EXECUTE FUNCTION mondek_policy_changed()
      """
    end
  end
end
