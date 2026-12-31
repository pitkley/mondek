# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPolicy do
  @moduledoc """
  Immutable comparison and explicitly activated live revisions.
  A removed policy has its own revision and nil manifest. An event keeps its
  original revision even when adoption, removal or reactivation races it.
  """
  require Mondek.Repo

  alias Mondek.{
    NotificationActivation,
    NotificationDestinations,
    NotificationOwnership,
    NotificationProject,
    NotificationProjectPreview,
    NotificationRestrictions,
    NotificationReviewInventory,
    Repo
  }

  @remove_salt "notification-comparison-removal-v1"

  def active_revision! do
    [[revision]] = Repo.cached_query!("SELECT revision FROM notification_policy_pointer").rows
    revision
  end

  def live? do
    [[live]] =
      Repo.cached_query!(
        "SELECT live FROM notification_policy_snapshots JOIN notification_policy_pointer USING (revision)"
      ).rows

    live
  end

  def live?(revision) do
    [[live]] =
      Repo.cached_query!("SELECT live FROM notification_policy_snapshots WHERE revision=$1", [
        revision
      ]).rows

    live
  end

  def ever_live? do
    Repo.query!("SELECT FROM notification_policy_snapshots WHERE live LIMIT 1").num_rows == 1
  end

  defdelegate compiled!(revision), to: Mondek.NotificationPolicyCache, as: :fetch!

  def snapshot!(revision) do
    [[manifest, endpoints]] =
      Repo.query!(
        "SELECT manifest, endpoints FROM notification_policy_snapshots WHERE revision=$1",
        [revision]
      ).rows

    if manifest, do: %{manifest: manifest, endpoints: endpoints, revision: revision}
  end

  def validate_actor!(actor) do
    unless is_binary(actor) and byte_size(actor) in 1..256 and String.trim(actor) != "",
      do: raise(ArgumentError, "Expected an operator identity")
  end

  def install(manifest, review_token, expected_revision, actor, opts \\ [])

  # Offline menus have no live executor. Reject even an otherwise valid
  # preview token before touching capacity, snapshots or endpoint bindings.
  def install(%{"version" => 2}, _, _, _, _), do: {:error, :invalid_project}

  def install(manifest, review_token, expected_revision, actor, opts)
      when is_binary(review_token) do
    live = Keyword.get(opts, :live, false)
    validate_actor!(actor)

    with {:ok, %{valid: true, revision: ^expected_revision}} <-
           NotificationProjectPreview.review(%{
             "manifest" => manifest,
             "review_token" => review_token
           }) do
      project = NotificationProject.compile!(manifest)
      install_project(project, manifest, review_token, expected_revision, actor, live, nil)
    else
      {:ok, %{valid: false}} -> {:error, :invalid_project}
      {:ok, _} -> {:error, :stale_revision}
      {:error, _} = error -> error
    end
  end

  def install(_, _, _, _, _), do: {:error, :stale_review}

  # Internal loopback qualification only. The public apply boundary stays
  # closed to version 2 until rollout qualification.
  if Mix.env() == :test do
    @doc false
    def rehearse_install(manifest, token, actor) do
      with {:ok, %{valid: true, revision: revision}, plan} <-
             NotificationProjectPreview.prepare_install(manifest, actor),
           {:ok, proof} <-
             Phoenix.Token.verify(MondekWeb.Endpoint, "review-notification-publication-v1", token,
               max_age: 900
             ),
           true <- plan.project.provider_review.loopback,
           true <- proof == plan.proof and MapSet.size(plan.approvals) > 0 do
        install_project(plan.project, manifest, token, revision, actor, true, plan)
      else
        _ -> {:error, :stale_review}
      end
    end
  end

  defp install_project(project, manifest, review_token, expected_revision, actor, live, plan) do
    file = Application.fetch_env!(:mondek, :notification_destinations)
    mounted = NotificationProjectPreview.mounted_file()
    owned = Map.keys(project.endpoints) |> Enum.sort()
    endpoints = Map.take(NotificationActivation.endpoint_identities(file), owned)

    bindings =
      for id <- owned do
        {identity(file, id), native_identity(id, endpoints[id]), project.endpoints[id]}
      end

    change(live, Map.delete(project, :provider_review), fn ->
      guard_mode!(live)

      if live and not live?() and Mondek.NotificationAdoption.blocks_activation?(),
        do: Repo.rollback(:unsent_legacy_work)

      if live, do: Mondek.NotificationCapacity.verify!(project)

      if plan,
        do: NotificationProjectPreview.verify_install!(project, manifest, mounted, plan),
        else: NotificationProjectPreview.verify!(manifest, review_token, mounted)

      case {snapshot!(expected_revision), live?(expected_revision)} do
        {%{manifest: ^manifest, endpoints: ^endpoints}, ^live} when is_nil(plan) ->
          expected_revision

        _ ->
          check_moves!(bindings)
          revision = record!(expected_revision, manifest, endpoints, actor, live)

          if plan,
            do:
              Mondek.NotificationPublication.publish!(
                revision,
                actor,
                project.provider_review,
                plan.approvals
              )

          Enum.each(bindings, &bind!(&1, revision))
          revision
      end
    end)
  end

  def review_removal do
    with file when is_map(file) <- Application.get_env(:mondek, :notification_destinations),
         mounted when mounted != :invalid <- NotificationProjectPreview.mounted_file(),
         {:ok, inventory} <- NotificationReviewInventory.read(1) do
      digest = NotificationProjectPreview.digest(:remove, inventory, file, mounted)

      {:ok,
       %{
         revision: inventory.revision,
         destinations: file.active_ids,
         drainers: Enum.sort(Map.keys(file.destinations) -- file.active_ids),
         delegated_work: Mondek.NotificationPublication.work(),
         disclosure: :all_installation_scopes,
         scopes: Enum.map(inventory.scopes, & &1.id),
         review_token: Phoenix.Token.sign(MondekWeb.Endpoint, @remove_salt, digest)
       }}
    else
      _ -> {:error, :unavailable}
    end
  end

  def remove(review_token, expected_revision, actor, opts \\ []) do
    live = Keyword.get(opts, :live, false)
    validate_actor!(actor)
    mounted = NotificationProjectPreview.mounted_file()

    with {:ok, epoch} <- removal_check(live, expected_revision) do
      change(live, nil, fn ->
        guard_mode!(live)
        inventory = NotificationReviewInventory.boundary()
        file = Application.get_env(:mondek, :notification_destinations)
        digest = NotificationProjectPreview.digest(:remove, inventory, file, mounted)

        unless inventory.revision == expected_revision and is_map(file) and
                 Phoenix.Token.verify(MondekWeb.Endpoint, @remove_salt, review_token,
                   max_age: 900
                 ) ==
                   {:ok, digest},
               do: Repo.rollback(:stale_review)

        if epoch && epoch != removal_epoch(), do: Repo.rollback(:stale_review)
        if live and Mondek.LegacyRecovery.outstanding?(), do: Repo.rollback(:outstanding_endpoint)

        recipients =
          Enum.map(file.active_ids, &owner(identity(file, &1))) |> Enum.reject(&is_nil/1)

        guard_removal!(["default" | recipients])

        if snapshot!(expected_revision),
          do: record!(expected_revision, nil, %{}, actor, false),
          else: expected_revision
      end)
    end
  end

  # Cross the writer gate once to finish any previously admitted capture or
  # staging transaction. Inspect owners without the exclusive lock, then
  # recheck the watermark and reviewed revision under the gate at commit.
  defp removal_check(false, _), do: {:ok, nil}

  defp removal_check(true, revision) do
    with {:ok, epoch} <-
           exclusive(fn ->
             if active_revision!() != revision, do: Repo.rollback(:stale_review)
             removal_epoch()
           end) do
      if live_coverage?() or live_debt?(), do: {:error, :outstanding_endpoint}, else: {:ok, epoch}
    end
  end

  defp removal_epoch do
    Repo.query!("SELECT last_value, is_called FROM notification_removal_epoch").rows
  end

  # Before staging there may be no occurrence yet. Legacy-only owners can
  # return to installation delivery without abandoning a live decision.
  defp live_coverage? do
    Repo.query!("""
      WITH owners(kind, owner_id, incident_id) AS (
        SELECT 'individual',stream_id,id FROM incidents WHERE status='open'
        UNION ALL SELECT 'condition',id,NULL FROM condition_incidents WHERE status='open'
        UNION ALL SELECT 'monitoring',id,NULL FROM monitoring_incidents WHERE status='open'
      )
      SELECT FROM owners o JOIN notification_decision_work w
        ON o.kind=w.kind AND o.owner_id=w.owner_id
      JOIN notification_policy_snapshots s ON s.revision=w.policy_revision
      WHERE s.live AND (o.incident_id IS NULL OR w.evidence->>'incident_id'=o.incident_id::text)
      LIMIT 1
    """).num_rows == 1
  end

  defp guard_mode!(false) do
    if live?(), do: Repo.rollback(:live_policy)
  end

  defp guard_mode!(true), do: :ok

  defp change(false, _, fun), do: exclusive(fun)

  defp change(true, project, fun),
    do: Mondek.NotificationCapacity.change(project, fn -> exclusive(fun) end)

  defp exclusive(fun) do
    case NotificationActivation.exclusive(fun) do
      {:error, :activation_timeout} ->
        [[pending]] =
          Repo.query!("SELECT count(*) FROM notification_restrictions WHERE status='pending'").rows

        {:error, {:activation_timeout, active_revision!(), pending}}

      result ->
        result
    end
  end

  defp record!(previous, manifest, endpoints, actor, live) do
    revision = previous + 1

    if match?(%{manifest: %{"version" => 2}}, snapshot!(previous)) or
         match?(%{"version" => 2}, manifest),
       do: Mondek.NotificationPublication.withdraw!(actor)

    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES ($1,$2,$3,$4,$5)",
      [revision, manifest, endpoints, actor, live]
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=$1", [revision])
    revision
  end

  def identity(file, id) do
    case file.destinations[id] do
      %{type: :webhook, url: url} ->
        physical = NotificationDestinations.endpoint(url)

        :crypto.hash(:sha256, :erlang.term_to_binary(physical, [:deterministic]))
        |> Base.encode16(case: :lower)

      %{type: :smtp, to: mailbox} ->
        NotificationOwnership.key(%{destination: "mailto:" <> mailbox, payload: %{}})
    end
  end

  def native_identity(_, %{"smtp" => key}), do: key

  def native_identity(id, %{"webhook" => hash}) do
    NotificationOwnership.key(%{
      destination: "webhook:" <> id,
      payload: %{"webhook_delivery" => %{"destination_hash" => hash}}
    })
  end

  defp owner(identity) do
    case Repo.query!("SELECT recipient FROM notification_endpoint_owners WHERE identity=$1", [
           identity
         ]).rows do
      [] -> nil
      [[name]] -> name
    end
  end

  defp check_moves!(bindings) do
    moves =
      for {identity, _, recipient} <- bindings,
          previous = owner(identity) || "default",
          previous != recipient,
          do: {identity, previous}

    for {identity, previous} <- moves, previous != "default" do
      if outstanding?(identity), do: Repo.rollback(:outstanding_endpoint)
    end

    if moves != [], do: guard_removal!(Enum.map(moves, &elem(&1, 1)))
  end

  defp guard_removal!(recipients) do
    NotificationRestrictions.guard!(recipients)

    if Enum.any?(recipients, &NotificationRestrictions.denied?(&1, "*")),
      do: Repo.rollback(:restricted_endpoint)
  end

  defp bind!({identity, native, recipient}, revision) do
    Repo.query!(
      """
      INSERT INTO notification_endpoint_owners(identity, recipient,revision) VALUES ($1,$2,$3)
      ON CONFLICT(identity) DO UPDATE SET recipient=excluded.recipient,revision=excluded.revision
      """,
      [identity, recipient, revision]
    )

    Repo.query!(
      """
      INSERT INTO notification_endpoint_aliases(identity,destination_identity) VALUES ($1,$2)
      ON CONFLICT DO NOTHING
      """,
      [identity, native]
    )
  end

  @unsettled """
  o.status IN ('pending','retrying','delivering','exhausted') OR
  EXISTS (SELECT FROM incidents WHERE id=o.incident_id AND status='open') OR
  EXISTS (SELECT FROM condition_incidents WHERE id=o.condition_incident_id AND status='open') OR
  EXISTS (SELECT FROM monitoring_incidents WHERE id=o.monitoring_incident_id AND status='open') OR
  EXISTS (SELECT FROM correlation_reservations WHERE occurrence_id=o.id AND status='reserved') OR
  -- Native closure can commit before the terminal message is staged.
  -- One closure settles an endpoint, except for monitoring where
  -- every attempted interruption requires its own restoration.
  (o.projection IS NOT NULL AND n.purpose='failure'
   AND EXISTS (SELECT FROM attempts WHERE occurrence_id=o.id)
   AND NOT EXISTS (
     SELECT FROM notification_obligations debt
     JOIN occurrences terminal ON terminal.obligation_id=debt.id
     WHERE debt.owner_kind=n.owner_kind AND debt.owner_id=n.owner_id
       AND debt.destination_identity=n.destination_identity AND debt.recipient=n.recipient
       AND debt.purpose='closure' AND (terminal.status IN ('delivered','expired')
         OR (terminal.status='superseded' AND EXISTS (
           SELECT FROM notification_exhaustion_actions audit
           WHERE audit.occurrence_id=terminal.id AND audit.action='abandon'
         )))
       AND debt.evidence_key=CASE WHEN n.owner_kind='monitoring'
         THEN n.evidence_key WHEN n.owner_kind='condition' AND o.projection->>'cycle' IS NOT NULL
         THEN 'closure/'||(o.projection->>'cycle') ELSE 'closure' END
   ))
  """

  defp live_debt? do
    Repo.query!("""
      SELECT FROM notification_obligations n JOIN occurrences o ON o.obligation_id=n.id
      JOIN notification_policy_snapshots s ON s.revision=(o.projection->>'revision')::bigint
      WHERE s.live AND o.projection IS NOT NULL AND (#{@unsettled})
      LIMIT 1
    """).num_rows == 1
  end

  defp outstanding?(identity) do
    Repo.query!(
      """
      SELECT 1 FROM notification_endpoint_aliases x WHERE x.identity=$1 AND (
        EXISTS (
          SELECT FROM notification_obligations n JOIN occurrences o ON o.obligation_id=n.id
          WHERE n.destination_identity=x.destination_identity AND (
            #{@unsettled}
          )
        ) OR EXISTS (
          SELECT FROM correlation_batches WHERE mondek_recipient(destination,payload)=x.destination_identity
          AND (status IN ('pending','delivering') OR terminal_status NOT IN ('none','accepted','expired'))
        ) OR EXISTS (
          SELECT FROM result_streams WHERE retired_at IS NULL AND (
            jsonb_exists(flap_delivery->'recipients',x.destination_identity) OR
            jsonb_exists(flap_delivery->'deferred_targets',x.destination_identity) OR
            mondek_recipient(flap_delivery#>>'{deferred_target,destination}', '{}'::jsonb)=x.destination_identity)
        )
      ) LIMIT 1
      """,
      [identity]
    ).num_rows == 1
  end
end
