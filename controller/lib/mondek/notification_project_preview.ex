# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProjectPreview do
  @moduledoc """
  Stateless operator review. File I/O and rule evaluation run outside database
  transactions. No activation, scheduling, synthetic probes or transport I/O.
  """
  alias Mondek.{
    NotificationActivation,
    NotificationBatchPolicy,
    NotificationDelivery,
    NotificationDestinations,
    NotificationProject,
    NotificationReviewInventory,
    NotificationRoutingPreview
  }

  @salt "notification-project-preview-v1"

  def review(request), do: preview(request, nil)

  @approval_salt "review-notification-publication-v1"

  def review(%{"manifest" => %{"version" => 2, "choice_groups" => groups}} = request, actor)
      when is_list(groups) do
    if Enum.all?(groups, &match?(%{"provider" => _}, &1)) do
      Mondek.NotificationPolicy.validate_actor!(actor)

      with {:ok, report, plan} <- preview(Map.delete(request, "review_token"), actor) do
        case request["review_token"] do
          nil ->
            {:ok, report}

          token ->
            if verify_approval(token, plan.proof) == :ok,
              do: {:ok, %{report | review_token: token}},
              else: {:error, {:conflict, "The review changed or expired. Preview again."}}
        end
      end
    else
      review(request)
    end
  end

  def review(request, _actor), do: review(request)

  def verify_approval(token, proof) do
    if Phoenix.Token.verify(MondekWeb.Endpoint, @approval_salt, token, max_age: 900) ==
         {:ok, proof}, do: :ok, else: :stale
  end

  @doc false
  def prepare_install(%{"version" => 2} = manifest, actor) do
    Mondek.NotificationPolicy.validate_actor!(actor)
    preview(%{"manifest" => manifest}, actor)
  end

  defp preview(%{"manifest" => manifest} = request, actor) do
    project =
      NotificationProject.compile_preview!(manifest) |> Mondek.NotificationProviderPreview.load()

    page = page!(request, "page")
    work_page = page!(request, "work_page")
    file = Application.get_env(:mondek, :notification_destinations)
    mounted = mounted_file()

    with {:ok, inventory} <-
           NotificationReviewInventory.read(work_page, page, project, not is_nil(actor)) do
      inventory = with_capacity(inventory, project, manifest)
      build(project, manifest, inventory, file, mounted, page, request["review_token"], actor)
    end
  rescue
    error in ArgumentError -> {:error, {:invalid, Exception.message(error)}}
  end

  defp with_capacity(inventory, project, manifest) do
    if manifest["version"] == 2 do
      capacity =
        Mondek.NotificationTransactions.status()
        |> Map.take([:limit, :reserved])
        |> Map.put(:dispatcher, Mondek.NotificationDispatcher.defaults())
        |> Map.put(:omissions, Mondek.NotificationOmission.limits())

      Map.merge(inventory, %{
        publication: Mondek.NotificationPublication.active(),
        provider_stamp: get_in(project, [:provider_review, :stamp]),
        decision_capacity: capacity
      })
    else
      inventory
    end
  end

  defp page!(request, field) do
    page = Map.get(request, field, 1)
    unless page in 1..1_000_000, do: raise(ArgumentError, "Invalid page")
    page
  end

  @doc false
  def mounted_file do
    if System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE") not in [nil, ""] do
      file = NotificationDestinations.runtime!(System.get_env())

      case NotificationActivation.preview(file) do
        {:ok, _} -> file
        _ -> :invalid
      end
    end
  rescue
    ArgumentError -> :invalid
  end

  defp identity(file) when is_map(file) do
    %{
      revision: file.revision,
      active: file.active_ids,
      endpoints: NotificationActivation.endpoint_identities(file)
    }
  end

  defp identity(_), do: %{revision: nil, active: [], endpoints: %{}}

  @doc false
  def digest(manifest, inventory, file, mounted),
    do: digest(manifest, inventory, file, mounted, runtime())

  defp runtime,
    do: {NotificationDelivery.enabled?(), NotificationBatchPolicy.sufficient_budget?()}

  defp digest(manifest, inventory, file, mounted, {enabled, budget}) do
    # Incident state, runtime impacts and work are live annotations. Only
    # published scopes, selectors and generation-bound declarations determine the review boundary.
    scopes =
      Enum.map(
        inventory.scopes,
        &{&1.id, &1.selector, &1[:assignment_generation], &1[:source_urgency]}
      )

    state =
      {inventory.revision, manifest, scopes, inventory.generation, identity(file),
       identity(mounted), mounted == :invalid, enabled}

    # An offline review spans pages. Bind the permissions used to build
    # every menu, including pages that have not yet been displayed.
    state =
      case manifest do
        %{"version" => 2} ->
          denied =
            Enum.map(inventory.scopes, fn scope ->
              Map.get(scope, :denied, []) |> Enum.uniq() |> Enum.sort()
            end)

          {:offline_provider_preview_v1, state, denied,
           Enum.map(inventory.scopes, & &1[:schemas]), inventory[:provider_stamp],
           inventory[:publication], Map.delete(inventory[:decision_capacity] || %{}, :reserved)}

        _ ->
          state
      end

    state =
      if is_map(manifest) and
           (Map.has_key?(manifest, "batch_hosts") or
              Enum.any?(manifest["routes"] || [], &Map.has_key?(&1, "batch"))) do
        renderers =
          for config <- [file, mounted],
              is_map(config),
              id <- Enum.sort(Map.keys(config.destinations)),
              do: {id, NotificationBatchPolicy.renderer(config, id)}

        # Tokens issued when batching was comparison-only cannot authorize live collection.
        {:live_batching_v1, budget, state, renderers,
         Enum.map(inventory.scopes, &Map.get(&1, :interval_seconds))}
      else
        state
      end

    :crypto.hash(:sha256, :erlang.term_to_binary(state, [:deterministic]))
  end

  @doc false
  def verify!(%{"version" => 2}, _, _), do: Mondek.Repo.rollback(:stale_review)

  def verify!(manifest, token, mounted) do
    inventory = NotificationReviewInventory.boundary()
    file = Application.get_env(:mondek, :notification_destinations)

    unless is_binary(token) and valid?(token, digest(manifest, inventory, file, mounted)),
      do: Mondek.Repo.rollback(:stale_review)

    inventory.revision
  end

  # A signed approval always covers the fully decoded policy. Only the
  # immediate recheck of this freshly prepared plan may use row versions.
  defp install_digest(manifest, inventory, file, mounted, settings) do
    scopes = Enum.map(inventory.scopes, &Map.drop(&1, [:schemas, :source_urgency]))
    common = digest(manifest, %{inventory | scopes: scopes}, file, mounted, settings)
    :crypto.hash(:sha256, :erlang.term_to_binary({:install_v1, common, inventory.versions}))
  end

  def verify_install!(project, manifest, mounted, plan) do
    inventory =
      NotificationReviewInventory.install_boundary(project) |> with_capacity(project, manifest)

    file = Application.get_env(:mondek, :notification_destinations)

    unless install_digest(manifest, inventory, file, mounted, runtime()) == plan.boundary,
      do: Mondek.Repo.rollback(:stale_review)
  end

  defp build(project, manifest, inventory, file, mounted, page, token, actor) do
    current = identity(file)
    candidate = identity(mounted)
    {enabled, _} = settings = runtime()
    digest = digest(manifest, inventory, file, mounted, settings)

    if valid?(token, digest) do
      available = MapSet.new(Map.keys(current.endpoints))

      {review, approvals} =
        if actor do
          unless project[:provider_review] && Enum.all?(project.choice_groups, & &1["provider"]),
            do: raise(ArgumentError, "Every group needs a provider")

          NotificationRoutingPreview.evaluate(
            Map.put(project, :target_revision, inventory.revision + 1),
            inventory.scopes,
            available,
            page,
            true
          )
        else
          {NotificationRoutingPreview.evaluate(project, inventory.scopes, available, page), nil}
        end

      review = NotificationBatchPolicy.preview(review, project, inventory.scopes, file)

      missing = (Map.keys(project.endpoints) -- Map.keys(current.endpoints)) |> Enum.sort()

      renderer_changes = NotificationBatchPolicy.renderer_changes(project, file, mounted)

      review =
        if map_size(renderer_changes) == 0 do
          review
        else
          update_in(review.batching.warnings, &(&1 ++ Map.values(renderer_changes)))
        end

      changed =
        if mounted do
          Enum.filter(project.selected, fn id ->
            candidate.endpoints[id] == nil or candidate.endpoints[id] != current.endpoints[id] or
              Map.has_key?(renderer_changes, id)
          end)
        else
          []
        end

      operator = project.operator["destination"]

      issues =
        review.blocked + length(Enum.uniq(missing ++ changed)) + review.conflict_count +
          length(review.unknown_blocks)

      valid =
        issues == 0 and is_map(file) and
          mounted != :invalid

      live = Mondek.NotificationPolicy.live?(inventory.revision)

      previous =
        if live,
          do: elem(Mondek.NotificationPolicy.compiled!(inventory.revision), 1)

      report =
        Map.merge(review, %{
          status:
            if(manifest["version"] == 2,
              do: "Offline choices · cannot apply",
              else: "Preview only · not active"
            ),
          live: live,
          missed: if(live, do: Mondek.NotificationMisses.list(page), else: []),
          routing_health: if(live, do: Mondek.NotificationRoutingHealth.status()),
          capacity: Mondek.NotificationCapacity.plan(previous, project),
          valid: valid,
          revision: inventory.revision,
          review_token: token || Phoenix.Token.sign(MondekWeb.Endpoint, @salt, digest),
          trust:
            "Installation and source IDs are reported by trusted clients. An impersonating client can bypass this boundary.",
          delivery_enabled: enabled,
          file_mode: is_map(file),
          running_revision: current.revision,
          file_active: current.active,
          proposed_selection: project.selected,
          missing_destinations: missing,
          mounted_revision: candidate.revision,
          mounted_active: candidate.active,
          mounted_status: mounted_status(mounted, changed),
          changed_destinations: changed,
          operator_notice: %{
            recipient: project.operator["recipient"],
            destination: operator,
            available: operator not in missing,
            mounted_available:
              mounted != nil and operator not in changed and operator not in missing,
            issue_count: issues,
            sent: false
          },
          excluded_evidence: ~w(other_scopes case_labels shared_counts private_payloads),
          transitions: %{
            held: "Recheck eligibility after controls end. No release in preview.",
            restored:
              "Follow attempted receivers only, subject to current disclosure. Never redirect.",
            timing:
              if Map.has_key?(review, :batching) do
                "Eligible Routine messages can wait for collection. Protected and Immediate actions bypass batching."
              else
                "Direct when eligible. Protected and Immediate actions bypass exact cases."
              end
          },
          legacy_work: Mondek.NotificationAdoption.inventory(inventory.work.page),
          delegated_work: Mondek.NotificationPublication.work(),
          existing_work: inventory.work
        })

      report =
        if manifest["version"] == 2 do
          Map.put(report, :delegation, %{
            capacity: inventory.decision_capacity,
            diagnostics: Mondek.NotificationOmission.diagnostics(),
            removal:
              "Pending decisions fall back. Existing omissions keep their original terms. Review send-now separately for eligible skipped actions."
          })
        else
          report
        end

      if actor do
        proof =
          Mondek.NotificationPublication.hash(
            {actor, digest, Enum.sort(approvals), :preserve_existing_omissions}
          )

        approval =
          Phoenix.Token.sign(MondekWeb.Endpoint, @approval_salt, proof)

        status =
          if MapSet.size(approvals) > 0,
            do: "Reviewed choices · apply to activate",
            else: "No authorized choices · cannot apply"

        {:ok,
         %{
           report
           | review_token: approval,
             status: status,
             valid: valid and MapSet.size(approvals) > 0
         },
         %{
           boundary: install_digest(manifest, inventory, file, mounted, settings),
           proof: proof,
           approvals: approvals,
           project: project
         }}
      else
        {:ok, report}
      end
    else
      {:error,
       {:conflict,
        "The project, inventory or receiver state changed or the review expired. Preview again."}}
    end
  end

  defp valid?(nil, _), do: true

  defp valid?(token, digest) when is_binary(token) do
    Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 900) == {:ok, digest}
  end

  defp valid?(_, _), do: false

  defp mounted_status(nil, _), do: "not_configured"
  defp mounted_status(:invalid, _), do: "invalid"
  defp mounted_status(_, []), do: "compatible"
  defp mounted_status(_, _), do: "changed"
end
