# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ReserveNotificationChoices do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_choice_scopes (
      id bigserial PRIMARY KEY,
      anchor uuid NOT NULL REFERENCES notification_decision_work(event_id) ON DELETE CASCADE,
      kind text NOT NULL CHECK(kind IN ('individual','condition')),
      episode uuid NOT NULL,
      partition bytea NOT NULL,
      critical boolean NOT NULL,
      impacts text[] NOT NULL,
      first_eligible timestamptz NOT NULL,
      revision integer NOT NULL DEFAULT 0 CHECK(revision BETWEEN 0 AND 4),
      material bigint NOT NULL,
      ceiling timestamptz,
      UNIQUE(kind,episode,partition,critical,impacts)
    )
    """

    execute """
    CREATE TABLE notification_selections (
      id bigserial PRIMARY KEY,
      scope_id bigint NOT NULL REFERENCES notification_choice_scopes ON DELETE CASCADE,
      revision integer NOT NULL,
      event_id uuid NOT NULL,
      material bigint NOT NULL,
      controls bigint NOT NULL,
      policy_revision bigint NOT NULL,
      menu jsonb NOT NULL,
      eligible timestamptz NOT NULL, deadline timestamptz NOT NULL,
      outcome text,
      dispositions jsonb,
      UNIQUE(scope_id,revision)
    )
    """

    create index(:notification_choice_scopes, [:anchor])
    create unique_index(:notification_selections, [:scope_id], where: "outcome IS NULL")
    create index(:notification_selections, [:deadline, :id], where: "outcome IS NULL")

    execute """
    CREATE TABLE notification_choice_claims (
      event_id uuid NOT NULL REFERENCES notification_decision_work ON DELETE CASCADE,
      fact text NOT NULL, recipient text NOT NULL, destination text NOT NULL,
      scope_id bigint NOT NULL REFERENCES notification_choice_scopes ON DELETE CASCADE,
      PRIMARY KEY(event_id,fact,recipient,destination)
    )
    """

    create index(:notification_choice_claims, [:scope_id])

    execute """
    CREATE TABLE notification_choice_sends (
      scope_id bigint NOT NULL REFERENCES notification_choice_scopes ON DELETE CASCADE,
      selection_id bigint NOT NULL REFERENCES notification_selections ON DELETE CASCADE,
      recipient text NOT NULL, destination text NOT NULL,
      action jsonb NOT NULL,
      PRIMARY KEY(scope_id,recipient,destination)
    )
    """

    create unique_index(:notification_choice_sends, [:selection_id, :recipient, :destination],
             name: :selected_notification_action
           )

    execute """
    CREATE TABLE notification_choice_obligations (
      selection_id bigint NOT NULL, recipient text NOT NULL, destination text NOT NULL,
      obligation_id uuid NOT NULL REFERENCES notification_obligations ON DELETE CASCADE,
      PRIMARY KEY(selection_id,recipient,destination,obligation_id),
      FOREIGN KEY(selection_id,recipient,destination) REFERENCES notification_choice_sends(selection_id,recipient,destination) ON DELETE CASCADE
    )
    """

    create index(:notification_choice_obligations, [:obligation_id])
  end

  def down do
    drop table(:notification_choice_obligations)
    drop table(:notification_choice_sends)
    drop table(:notification_choice_claims)
    drop table(:notification_selections)
    drop table(:notification_choice_scopes)
  end
end
