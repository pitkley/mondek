# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.FenceNotificationRemoval do
  use Ecto.Migration

  def up do
    # Unlike a singleton counter this never serializes unrelated deliveries.
    # A rollback may invalidate a removal check, which is safe to retry.
    execute "CREATE SEQUENCE notification_removal_epoch"

    execute """
    CREATE FUNCTION mondek_notification_removal_changed() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM nextval('notification_removal_epoch');
      RETURN NULL;
    END
    $$
    """

    execute """
    CREATE TRIGGER notification_removal_capture AFTER INSERT ON notification_decision_work
    FOR EACH ROW EXECUTE FUNCTION mondek_notification_removal_changed()
    """

    execute """
    CREATE TRIGGER notification_removal_message AFTER INSERT OR UPDATE OF status ON occurrences
    FOR EACH ROW WHEN (NEW.projection IS NOT NULL)
    EXECUTE FUNCTION mondek_notification_removal_changed()
    """
  end

  def down do
    execute "DROP TRIGGER notification_removal_capture ON notification_decision_work"
    execute "DROP TRIGGER notification_removal_message ON occurrences"
    execute "DROP FUNCTION mondek_notification_removal_changed()"
    execute "DROP SEQUENCE notification_removal_epoch"
  end
end
