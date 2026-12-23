# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationLegacyAdmission do
  @moduledoc """
  Legacy bytes have no complete disclosure manifest. Never infer authority from
  a matching route, even for a recovery or a previously attempted exact batch.
  Call under shared activation after locking the native owner and message.
  """
  alias Mondek.{
    NotificationDelivery,
    NotificationOwnership,
    NotificationPolicy,
    NotificationRestrictions,
    Repo
  }

  def payload(notice) do
    cond do
      NotificationPolicy.live?() -> Mondek.LegacyRecovery.authorized_payload(notice)
      drain?(notice) -> {:ok, notice.payload}
      true -> :blocked
    end
  end

  def allowed?(notice), do: not NotificationPolicy.live?() and drain?(notice)

  defp drain?(notice), do: not NotificationPolicy.ever_live?() or reviewed_drain?(notice)

  # Reviewed removal restores installation-wide delivery. Later denials
  # override that grant even after restart, a renamed webhook or retirement.
  defp reviewed_drain?(notice) do
    case NotificationDelivery.route(notice) do
      {:destination, id} ->
        file = Application.fetch_env!(:mondek, :notification_destinations)
        physical = NotificationPolicy.identity(file, id)
        native = NotificationOwnership.key(notice)

        owners =
          Repo.query!(
            """
            SELECT recipient FROM notification_endpoint_owners
            WHERE identity=$1 OR identity IN (
              SELECT identity FROM notification_endpoint_aliases WHERE destination_identity=$2)
            """,
            [physical, native]
          ).rows

        recipients = ["default" | Enum.map(owners, &hd/1)]
        NotificationRestrictions.guard!(recipients)
        # Re-read after waiting on any concurrent denial. Without provenance
        # even a scoped denial can apply to this payload.
        Repo.query!(
          """
          SELECT 1 FROM notification_restrictions
          WHERE recipient=ANY($1) AND status<>'cancelled' LIMIT 1
          """,
          [recipients]
        ).num_rows == 0

      _ ->
        false
    end
  end
end
