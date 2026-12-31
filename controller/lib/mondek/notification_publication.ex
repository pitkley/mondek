# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPublication do
  @moduledoc """
  Durable authority for the reviewed controller rehearsal. A publication
  always gets a new immutable policy revision, even on credential rotation.
  Private file contents stay in the local dispatcher owner's protected table.
  """
  alias Mondek.{
    ContextEvidence,
    NotificationPolicy,
    NotificationProvider,
    NotificationProviderPreview,
    NotificationProject,
    Repo
  }

  require Repo
  @test_build Mix.env() == :test

  def hash(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  defp identity(config),
    do:
      :crypto.mac(:hmac, :sha256, MondekWeb.Endpoint.config(:secret_key_base), [
        "notification-publication-v1",
        config.stamp
      ])

  def collect(project, scope, row, prior) do
    for %{provider: provider} = group <- Map.get(row, :choice_groups, []),
        provider.status == "conditional",
        generation = scope.source_urgency.authorized_generation,
        not is_nil(generation),
        reduce: prior do
      acc ->
        {schema, _} = scope.schemas || {nil, nil}
        fingerprint = if schema, do: ContextEvidence.fingerprint(schema)

        menu =
          Map.merge(group, %{
            key: {{project.target_revision, :individual, scope.id, []}, nil, nil},
            group_ids: [group.id]
          })

        Enum.reduce(variants(menu), acc, fn variant, stamps ->
          if review = review_variant(variant, menu, project.provider_review.profile) do
            if MapSet.size(stamps) >= 100_000,
              do: raise(ArgumentError, "Too many provider approvals")

            MapSet.put(
              stamps,
              stamp(scope.id, generation, fingerprint, review.permission, provider.inputs)
            )
          else
            stamps
          end
        end)
    end
  end

  defp review_variant(menu, menu, profile), do: NotificationProvider.review(menu, profile)

  # Settling a sibling may make two previously distinct choices identical.
  # Leave that projection unapproved and retain the prior omission terms.
  defp review_variant(reduced, _, profile) do
    NotificationProvider.review(reduced, profile)
  rescue
    ArgumentError -> nil
  end

  # Timers and operator rescue can settle any subset of omitted destinations
  # between votes. Bound the closure, including menus reached in several steps.
  defp variants(menu), do: variants([menu], [menu])
  defp variants([], seen), do: seen

  defp variants([current | rest], seen) do
    steps =
      for option <- current.alternatives, reduce: [] do
        acc ->
          settled =
            Enum.map(option.sends, & &1.destination) ++
              for(o <- option.omissions, o["disposition"] == "replaced", do: o["destination"])

          singles =
            for o <- option.omissions, o["disposition"] != "replaced", do: [o["destination"]]

          [settled | singles] ++ acc
      end

    {queue, seen} =
      Enum.reduce(Enum.uniq(steps), {rest, seen}, fn step, {queue, seen} = acc ->
        reduced = Mondek.NotificationSelection.reduce_menu(current, step)

        cond do
          reduced.fallback == [] or reduced.alternatives == [] or reduced in seen -> acc
          length(seen) >= 64 -> raise ArgumentError, "Too many reduced notification menus"
          true -> {[reduced | queue], [reduced | seen]}
        end
      end)

    variants(queue, seen)
  end

  defp stamp(id, generation, schema, permission, inputs),
    do: hash({id, generation, schema, permission, Enum.sort(inputs)})

  def approved?(config, menu, c), do: approved?(config, menu, c, menu)

  def approved?(config, menu, c, full) do
    authorize!(config, menu, c, full)
    true
  rescue
    _ in [ArgumentError, KeyError, MatchError, FunctionClauseError, BadMapError] -> false
  end

  def authorize!(config, menu, c, full) do
    audiences = NotificationProvider.review(full, config.profile).audiences
    review = NotificationProvider.review(menu, config.profile)

    inputs =
      Enum.reduce(audiences, config.inputs, fn r, acc ->
        Enum.filter(acc, &(&1 in Map.fetch!(config.audiences, r)))
      end)

    stamps =
      for {_, _, pins} <- menu.support, p <- pins, uniq: true do
        grants = get_in(c.evidence, ["provider_grants", menu.id, p["id"]]) || []
        true = Enum.all?(audiences, &(&1 in grants))

        stamp(
          p["id"],
          p["context_generation"],
          p["context_fingerprint"],
          review.permission,
          inputs
        )
      end

    true = stamps != []

    true =
      Repo.cached_query!(
        "SELECT FROM notification_menu_approvals WHERE publication=$1 AND stamp=ANY($2::bytea[])",
        [Ecto.UUID.dump!(config.version), stamps]
      ).num_rows == length(stamps)

    fields =
      MapSet.new(inputs, fn
        "menu" -> review.permission
        "health" -> :health
        "requested_urgency" -> :requested_urgency
        code -> {:context, code}
      end)

    %{provider: fields, audiences: Map.new(review.audiences, &{&1, fields})}
  end

  def active do
    case Repo.cached_query!(
           "SELECT id,revision,profile_stamp FROM notification_provider_publications WHERE withdrawn_at IS NULL",
           []
         ).rows do
      [[id, revision, stamp]] -> {id, revision, stamp}
      [] -> nil
    end
  end

  @salt "notification-provider-withdrawal-v1"
  @terms "Stop new decisions. Pending decisions revert to their authorized fallback. Earlier omissions keep their original terms. Review send-now separately."

  def review_withdrawal(actor) do
    NotificationPolicy.validate_actor!(actor)

    case active() do
      nil ->
        {:error, :no_provider}

      {_, revision, _} = current ->
        token = Phoenix.Token.sign(MondekWeb.Endpoint, @salt, hash({current, actor, @terms}))
        {:ok, %{revision: revision, terms: @terms, work: work(), review_token: token}}
    end
  end

  def withdraw(token, actor) do
    NotificationPolicy.validate_actor!(actor)

    Mondek.NotificationActivation.exclusive(fn ->
      with {_, revision, _} = current <- active(),
           {:ok, stamp} <- Phoenix.Token.verify(MondekWeb.Endpoint, @salt, token, max_age: 300),
           true <- stamp == hash({current, actor, @terms}) do
        withdraw!(actor)
        %{revision: revision, work: work()}
      else
        _ -> Repo.rollback(:stale_review)
      end
    end)
  end

  # These counts describe the current workload. They are intentionally
  # excluded from review identity so completions cannot invalidate a stop.
  def work do
    [[pending, started, scheduled, silent, earliest, unsent]] =
      Repo.cached_query!(
        """
        SELECT count(*) FILTER(WHERE started_at IS NULL),count(started_at),
          (SELECT count(*) FROM notification_omissions WHERE state='waiting' AND due_at IS NOT NULL),
          (SELECT count(*) FROM notification_omissions WHERE state='waiting' AND due_at IS NULL),
          (SELECT min(due_at) FROM notification_omissions WHERE state='waiting'),
          (SELECT count(*) FROM notification_choice_sends s
           JOIN notification_selections d ON d.id=s.selection_id
           JOIN notification_choice_scopes cs ON cs.id=s.scope_id
           WHERE cs.retired_at IS NULL AND
             ((cs.kind='individual' AND EXISTS (SELECT FROM incidents i WHERE i.id=cs.episode AND i.status='open'))
             OR (cs.kind='condition' AND EXISTS (SELECT FROM condition_incidents i WHERE i.id=cs.episode AND i.status='open')))
             AND NOT EXISTS (SELECT FROM jsonb_array_elements(d.menu->'fallback') f WHERE f->>'destination'=s.destination)
             AND NOT EXISTS (SELECT FROM notification_choice_obligations o
               JOIN occurrences m ON m.obligation_id=o.obligation_id
               WHERE o.selection_id=d.id AND o.destination=s.destination AND m.status='delivered'))
        FROM notification_selections WHERE outcome IS NULL
        """,
        []
      ).rows

    %{
      pending: pending,
      started: started,
      scheduled: scheduled,
      no_reminder: silent,
      earliest_due: earliest,
      undelivered_replacements: unsent
    }
  end

  def withdraw!(actor) do
    true = Repo.in_transaction?()
    Repo.cached_query!("SELECT pg_advisory_xact_lock(774032)", [])

    Repo.cached_query!(
      "UPDATE notification_provider_publications SET withdrawn_at=clock_timestamp(),withdrawn_by=$1 WHERE withdrawn_at IS NULL",
      [actor]
    )
  end

  def publish!(revision, actor, config, stamps) do
    true = @test_build and Repo.in_transaction?()
    id = Ecto.UUID.bingenerate()

    Repo.cached_query!(
      "INSERT INTO notification_provider_publications(id,revision,profile_stamp,published_by) VALUES ($1,$2,$3,$4)",
      [id, revision, identity(config), actor]
    )

    Repo.cached_query!(
      "INSERT INTO notification_menu_approvals(publication,stamp) SELECT $1,unnest($2::bytea[])",
      [id, MapSet.to_list(stamps)]
    )
  end

  def withdrawn?(nil), do: false

  def withdrawn?(id),
    do:
      Repo.cached_query!(
        "SELECT FROM notification_provider_publications WHERE id=$1 AND withdrawn_at IS NOT NULL",
        [id]
      ).num_rows == 1

  def choices(%{
        live: true,
        project: %{choice_groups: groups},
        revision: revision,
        current: %{revision: revision}
      }) do
    Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774032)", [])

    case configuration() do
      {:ok, %{revision: ^revision} = config} ->
        {groups, config, 0, 2000, Ecto.UUID.dump!(config.version)}

      _ ->
        nil
    end
  end

  def choices(_), do: nil

  def restore do
    unless @test_build, do: raise(ArgumentError, "Provider rehearsal is disabled")

    if :ets.whereis(__MODULE__) == :undefined,
      do: :ets.new(__MODULE__, [:set, :named_table, :protected])

    :ets.delete_all_objects(__MODULE__)

    with {id, revision, stamp} <- active(),
         %{manifest: manifest} <- NotificationPolicy.snapshot!(revision),
         project = NotificationProject.compile_preview!(manifest),
         config = NotificationProviderPreview.transport!(project),
         true <- config.loopback and identity(config) == stamp do
      loaded =
        Map.merge(config, %{
          version: Ecto.UUID.load!(id),
          revision: revision,
          groups: project.choice_groups,
          timeout_ms: config.transport_timeout_ms
        })

      :ets.insert(__MODULE__, {id, loaded})
    end

    :ok
  rescue
    ArgumentError -> :unavailable
  end

  def configuration do
    with {id, _, _} <- active(), [{^id, config}] <- :ets.lookup(__MODULE__, id) do
      {:ok, config}
    else
      _ -> :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end
end
