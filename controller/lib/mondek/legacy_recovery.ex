# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.LegacyRecovery do
  @moduledoc """
  Review one legacy recovery, preserving its original receiver, job and
  credits. Keep the legacy payload immutable and use only a separately
  approved projection at admission. Abandonment requires no disclosure.
  """
  import Ecto.Query

  alias Mondek.{
    Assignment,
    Attempt,
    CorrelationDelivery,
    Incident,
    Maintenance,
    Monitoring,
    NotificationActivation,
    NotificationDelivery,
    NotificationObligation,
    NotificationOwnership,
    NotificationPolicy,
    NotificationProject,
    NotificationProjection,
    NotificationRestrictions,
    NotificationScheduler,
    Occurrence,
    Repo,
    ResultStream
  }

  @salt "legacy-recovery-v1"
  @recoveries ~w(resolved flapping_recovery)

  def review(id, action, actor), do: change(id, action, actor, :review)
  def resolve(id, action, token, actor), do: change(id, action, actor, {:resolve, token})

  defp change(id, action, actor, operation) when action in ~w(recover abandon) do
    NotificationPolicy.validate_actor!(actor)

    Repo.transaction(fn ->
      NotificationActivation.lock!()
      revision = NotificationPolicy.active_revision!()
      unless NotificationPolicy.live?(revision), do: Repo.rollback(:inactive_route)
      Maintenance.lock!(:shared)
      row = Repo.get(Occurrence, id) || Repo.rollback(:unknown_message)
      unless is_nil(row.projection) and row.kind in @recoveries, do: Repo.rollback(:not_recovery)
      CorrelationDelivery.lock_native!(row)
      context = Monitoring.lock_delivery_context!(row)
      row = Repo.one!(from o in Occurrence, where: o.id == ^id, lock: "FOR UPDATE")
      at = NotificationScheduler.now()

      unless row.status in ~w(pending retrying exhausted delivering) and
               NotificationObligation.current?(row),
             do: Repo.rollback(:not_pending)

      cutoff = DateTime.add(at, -Mondek.NotificationWorker.timeout(nil), :millisecond)

      if Repo.exists?(
           from a in Attempt,
             where:
               a.occurrence_id == ^id and
                 (a.status == "accepted" or (a.status == "started" and a.started_at > ^cutoff))
         ),
         do: Repo.rollback(:delivery_in_progress)

      prior = approved(id)

      projection =
        if action == "recover" do
          # A previous transport attempt commits to its original bytes.
          unless is_nil(prior) and row.status == "pending" and
                   not NotificationObligation.attempted?(id) and
                   not NotificationDelivery.expired?(row, at) and
                   Monitoring.delivery_context_eligibility(row, context, at) == :eligible,
                 do: Repo.rollback(:not_recoverable)

          prepare!(row, context, revision)
        end

      details = %{
        id: id,
        action: action,
        recipient: projection && projection["recipient"],
        destination: destination(row),
        contributors:
          if(projection, do: projection["manifest"]["supporter_ids"] |> length(), else: 0),
        warning:
          if(action == "recover",
            do: "Send only the authorized recovery to the original receiver.",
            else: "End recovery delivery permanently. The receiver may still show an open alert."
          )
      }

      claim =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary(
            {actor, revision, details, projection, prior, row.status, row.transport_expires_at},
            [:deterministic]
          )
        )

      case operation do
        :review ->
          Map.put(details, :review_token, Phoenix.Token.sign(MondekWeb.Endpoint, @salt, claim))

        {:resolve, token} ->
          unless is_binary(token) and
                   Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 300) ==
                     {:ok, claim},
                 do: Repo.rollback(:stale_review)

          Repo.query!(
            "INSERT INTO notification_legacy_recoveries(occurrence_id, action,actor,policy_revision,projection) VALUES ($1,$2,$3,$4,$5)",
            [Ecto.UUID.dump!(id), action, actor, revision, projection]
          )

          if action == "abandon" do
            Monitoring.change(row, %{status: "superseded"})
            %{id: id, status: "abandoned"}
          else
            Monitoring.change(row, %{gate_revision: row.gate_revision + 1})
            %{id: id, status: "pending"}
          end
      end
    end)
  end

  defp change(_, _, _, _), do: {:error, :invalid_action}

  defp destination(row) do
    get_in(row.payload, ["webhook_delivery", "destination_id"]) ||
      get_in(row.payload, ["email", "destination_id"]) || "legacy"
  end

  def outstanding? do
    Repo.query!("""
      SELECT FROM notification_legacy_recoveries r JOIN occurrences o ON o.id=r.occurrence_id
      WHERE r.action='recover' AND o.status IN ('pending','retrying','delivering','exhausted') LIMIT 1
    """).num_rows == 1
  end

  defp approved(id) do
    case Repo.query!(
           "SELECT projection FROM notification_legacy_recoveries WHERE occurrence_id=$1 AND action='recover'",
           [Ecto.UUID.dump!(id)]
         ).rows do
      [[projection]] -> projection
      [] -> nil
    end
  end

  defp authority(row, revision) do
    snapshot = NotificationPolicy.snapshot!(revision)
    project = NotificationProject.compile!(snapshot.manifest)

    with {:destination, id} <- NotificationDelivery.route(row),
         recipient when is_binary(recipient) <- project.endpoints[id],
         endpoint when is_map(endpoint) <- snapshot.endpoints[id],
         true <-
           NotificationPolicy.native_identity(id, endpoint) == NotificationOwnership.key(row) do
      NotificationRestrictions.guard!([recipient, "default"])
      denied = NotificationRestrictions.by_scope([recipient, "default"])

      if Enum.any?(denied, fn {_, ids} -> "default" in ids end),
        do: :blocked,
        else: {:ok, id, project, recipient, denied}
    else
      _ -> :blocked
    end
  end

  defp prepare!(row, context, revision) do
    {sources, incident_id} = sources(row, context)

    purpose =
      cond do
        row.kind == "flapping_recovery" ->
          "flapping_recovery"

        context.kind == :monitoring and context.incident.closure_reason == "monitoring_restored" ->
          "monitoring_restored"

        true ->
          "resolved"
      end

    with {:ok, id, project, recipient, denied} <- authority(row, revision),
         {:ok, body, manifest} <-
           NotificationProjection.legacy_recovery(
             row.id,
             incident_id,
             purpose,
             sources,
             project,
             recipient,
             denied
           ),
         target = NotificationDelivery.named_target(id),
         true <- NotificationOwnership.key(target) == NotificationOwnership.key(row),
         safe = %{row | payload: target.payload, projection: %{"manifest" => manifest}},
         {:ok, encoded} <-
           NotificationDelivery.render_projection(safe, NotificationProjection.body(body)) do
      %{
        "recipient" => recipient,
        "destination" => id,
        "manifest" => manifest,
        "payload" => encoded.payload
      }
    else
      _ -> Repo.rollback(:no_current_grant)
    end
  end

  # Called while the native owner and occurrence are locked. Never use
  # the old installation-wide payload if any dependency was revoked.
  def authorized_payload(%{kind: kind} = row) when kind in @recoveries do
    with %{
           "payload" => payload,
           "manifest" => manifest,
           "recipient" => recipient,
           "destination" => id
         } <- approved(row.id),
         {:ok, ^id, project, ^recipient, denied} <-
           authority(row, NotificationPolicy.active_revision!()),
         true <- NotificationProjection.permitted?(manifest, project, recipient, denied),
         true <-
           NotificationOwnership.key(%{row | payload: payload}) == NotificationOwnership.key(row) do
      {:ok, payload}
    else
      _ -> :blocked
    end
  end

  def authorized_payload(_), do: :blocked

  defp sources(row, %{kind: kind, incident: owner}) do
    key = NotificationOwnership.key(row)

    field =
      %{
        individual: :incident_id,
        condition: :condition_incident_id,
        monitoring: :monitoring_incident_id
      }[kind]

    attempts =
      from o in Occurrence,
        where:
          is_nil(o.projection) and field(o, ^field) == ^owner.id and o.kind not in @recoveries and
            fragment("mondek_recipient(?,?)=?", o.destination, o.payload, ^key) and
            fragment("EXISTS(SELECT FROM attempts WHERE occurrence_id=?)", o.id)

    unless Repo.exists?(attempts), do: Repo.rollback(:unknown_provenance)
    {contributors(kind, owner, attempts), disclosed_id(attempts, owner.id)}
  end

  # The owner and endpoint come from the attempted native occurrence.
  # Only repeat the owner UUID if this receiver accepted it as incident.id.
  # A template may have hidden it even if present in the private document.
  defp disclosed_id(attempts, id) do
    body =
      Repo.one(
        from o in attempts,
          where: o.status == "delivered" and not is_nil(o.payload["webhook_delivery"]["body"]),
          order_by: [asc: o.inserted_at, asc: o.id],
          limit: 1,
          select: o.payload["webhook_delivery"]["body"]
      )

    with true <- is_binary(body),
         {:ok, %{"incident" => %{"id" => ^id}}} <- Jason.decode(body) do
      id
    else
      _ -> nil
    end
  end

  defp contributors(:monitoring, owner, _) do
    selector =
      case owner.scope_kind do
        "runner" -> %{"kind" => "runner", "runner_id" => owner.runner_id}
        "coverage" -> %{"kind" => "coverage", "coverage_source_id" => owner.source_id}
      end

    [%{"id" => owner.scope_key, "selector" => selector}]
  end

  defp contributors(kind, owner, attempts) do
    query =
      from i in Incident,
        join: s in ResultStream,
        on: s.id == i.stream_id,
        join: a in Assignment,
        on: a.id == s.assignment_id,
        select: {s.id, a.runner_id, a.source_id, a.source_key, s.result_key},
        distinct: true,
        limit: 5001

    query =
      if kind == :individual do
        from i in query, where: i.id == ^owner.id
      else
        # Shared legacy openings identify the particular contributing member.
        # Never substitute the last member, whose observation closed the group.
        ids = from o in attempts, select: fragment("?->>'contribution_id'", o.payload)

        from i in query,
          where:
            i.condition_incident_id == ^owner.id and fragment("?::text", i.id) in subquery(ids)
      end

    for {stream, runner, source, check, output} <- Repo.all(query) do
      %{
        "id" => "output:" <> stream,
        "selector" => %{
          "kind" => "health",
          "runner_id" => runner,
          "source_id" => source,
          "check_key" => check,
          "output_key" => output
        }
      }
    end
  end
end
