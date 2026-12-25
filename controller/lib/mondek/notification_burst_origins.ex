# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBurstOrigins do
  @moduledoc "Inherit collection policy only from unanimous attempted opening obligations."
  alias Mondek.{Repo, Incident}

  def inherit(%{"purpose" => "closure", "incident" => id} = p, versions) when is_binary(id) do
    ids = Enum.map(versions, &Ecto.UUID.dump!(&1.id))

    obligations =
      Repo.query!(
        "SELECT DISTINCT o.obligation_id::text FROM occurrences o JOIN attempts a ON a.occurrence_id=o.id JOIN notification_burst_links l ON l.attempt_id=a.id WHERE o.id=ANY($1)",
        [ids]
      ).rows
      |> MapSet.new(&hd/1)

    if MapSet.size(obligations) == 0 do
      Map.delete(p, "batch")
    else
      reason =
        case Repo.get!(Incident, id).closure_reason do
          "measured_recovery" ->
            "measured_recovery"

          reason
          when reason in ~w(configuration_changed condition_changed source_removed check_retired publisher_replaced publisher_retired) ->
            "withdrawal"

          _ ->
            "closure"
        end

      terminal = Map.merge(p, %{"boundary" => reason, "burst_origins" => true})
      if compatible?(versions, obligations), do: terminal, else: Map.delete(terminal, "batch")
    end
  end

  def inherit(p, _), do: Map.delete(p, "batch")

  defp compatible?(versions, obligations) do
    Enum.all?(versions, fn o ->
      p = o.projection

      o.obligation_id in obligations and is_map(p["batch"]) and p["delivery_class"] == "routine" and
        p["purpose"] == "failure" and !p["protected"] and !p["episode"]
    end) and
      length(
        Enum.uniq_by(versions, fn o ->
          {o.projection["revision"], o.projection["batch"],
           Map.delete(o.payload, "occurrence_id")}
        end)
      ) == 1
  end

  def pending_acceptance?(%{projection: %{"batch" => _}} = row) do
    Repo.query!(
      """
        SELECT FROM notification_window_members m JOIN notification_windows w ON w.id=m.window_id
        JOIN notification_bursts b ON b.id=w.id
        WHERE m.incident_id=$2 AND m.obligation_id=$1 AND m.frozen AND NOT w.repair_done AND b.receipt='accepted'
      """,
      [Ecto.UUID.dump!(row.obligation_id), Ecto.UUID.dump!(row.incident_id)]
    ).num_rows > 0
  end

  def pending_acceptance?(_), do: false

  def wait(%{status: "retrying", projection: %{"batch" => _}} = row) do
    [[seconds]] =
      Repo.query!(
        """
          SELECT coalesce(ceil(extract(epoch FROM max(b.fallback_at)-statement_timestamp())),0)::integer
          FROM notification_burst_links l JOIN attempts a ON a.id=l.attempt_id
          JOIN notification_bursts b ON b.id=l.burst_id WHERE a.occurrence_id=$1
        """,
        [Ecto.UUID.dump!(row.id)]
      ).rows

    seconds
  end

  def wait(_), do: 0

  def busy?(%{"burst_origins" => true, "origins" => ids}) do
    Repo.query!(
      """
      SELECT FROM attempts a LEFT JOIN notification_burst_links l ON l.attempt_id=a.id
      WHERE a.occurrence_id=ANY($1) AND a.status='started' AND
        (l.attempt_id IS NOT NULL OR a.started_at>statement_timestamp()-interval '60 seconds'
         OR EXISTS(SELECT FROM oban_jobs j WHERE j.args->'receipt'->>'attempt'=a.id::text
            AND j.state IN ('available','scheduled','executing','retryable'))) LIMIT 1
      """,
      [Enum.map(ids, &Ecto.UUID.dump!/1)]
    ).num_rows > 0
  end

  def busy?(_), do: false
end
