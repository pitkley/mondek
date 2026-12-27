# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPolicyFixture do
  @moduledoc false
  alias Mondek.Repo

  def reset! do
    result =
      Repo.transaction(fn ->
        Repo.query!(
          "TRUNCATE notification_policy_snapshots, notification_endpoint_owners, notification_recipient_guards, notification_restrictions, notification_policy_pointer CASCADE"
        )

        Repo.query!(
          "INSERT INTO notification_policy_snapshots(revision, actor) VALUES (0,'installation')"
        )

        Repo.query!("INSERT INTO notification_policy_pointer(revision) VALUES (0)")

        if Repo.query!("SELECT to_regclass('notification_decision_signals') IS NOT NULL").rows ==
             [
               [true]
             ],
           do: Repo.query!("TRUNCATE notification_decision_signals")
      end)

    :ok = Supervisor.terminate_child(Mondek.Supervisor, Mondek.NotificationPolicyCache)
    {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, Mondek.NotificationPolicyCache)
    result
  end
end
