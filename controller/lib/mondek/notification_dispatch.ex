# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDispatch do
  @moduledoc """
  Once-only internal dispatch. The private configuration reader is supplied by
  the isolated controller fixture. Only the bounded JSON projection leaves the
  controller. Neither requests nor provider responses are Oban arguments.
  """
  alias Mondek.{
    ContextEvaluation,
    ContextEvidence,
    NotificationPartitions,
    NotificationProvider,
    NotificationQualification,
    NotificationScheduler,
    NotificationSelection,
    Repo
  }

  require Repo
  @test_build Mix.env() == :test

  # Protected, unnamed in-memory configuration. Only the fixture owner can
  # publish a revision. The lock-time lookup never reads a file or calls a server.
  def new_source, do: :ets.new(__MODULE__, [:set, :protected])
  # The fixture has one controller-wide source. Persist withdrawal on
  # outstanding decisions so a restart or competing deadline worker cannot
  # mistake it for a provider timeout during reassessment.
  def publish(source, config) do
    version = Ecto.UUID.generate()
    current = if config, do: Ecto.UUID.dump!(version)
    reconcile(fn -> current end, fn -> :ets.insert(source, {:current, {version, config}}) end)
  end

  @doc false
  def recover(:installed), do: Mondek.NotificationPublication.restore()
  def recover(source), do: reconcile(fn -> revision(source) end, fn -> true end)

  defp reconcile(current, publish) do
    {:ok, true} =
      Repo.transaction(fn ->
        # Serialize publication with reservations. Stamp obsolete work before
        # exposing the replacement or starting any recovery lane.
        Repo.cached_query!("SELECT pg_advisory_xact_lock(774032)", [])

        Repo.cached_query!(
          """
          UPDATE notification_selections SET result='removed',deadline=least(deadline,clock_timestamp())
          WHERE outcome IS NULL AND ($1::uuid IS NULL OR provider_revision<>$1)
          """,
          [current.()]
        )

        publish.()
      end)

    true
  end

  def run(id, source) do
    with {:ok, config} <- configuration(source),
         {:ok, snapshot} when is_map(snapshot) <-
           locked(id, fn c, d -> snapshot(c, d, config) || :changed end),
         {:ok, body, binding} <- prepare(snapshot, config),
         {:ok, ^config} <- configuration(source),
         {:ok, {:send, expires}} <-
           locked(id, fn c, d ->
             if is_nil(d.started_at) and snapshot(c, d, config) == snapshot and
                  configuration(source) == {:ok, config},
                do: start!(id, binding, config.version),
                else: :changed
           end) do
      request(id, source, config, snapshot, body, binding, expires)
    else
      {:ok, :reassess} ->
        {:error, :reassess}

      failure ->
        locked(id, fn _, d ->
          if is_nil(d.started_at) do
            current = revision(source)

            obsolete =
              is_nil(current) or
                (not is_nil(d.provider_revision) and d.provider_revision != current)

            NotificationSelection.choose!(
              id,
              nil,
              cond do
                obsolete -> "removed"
                failure == {:ok, :changed} -> "changed"
                true -> "unavailable"
              end
            )
          end
        end)
    end
  end

  # A delayed staging job carries only the expected publication identity.
  # Resolve the groups under the same advisory lock as withdrawal.
  @doc false
  def stage(event, source, expected) when is_binary(expected) do
    NotificationQualification.stage_choices(event, {:published, source, expected})
  end

  @doc false
  def choices_locked(source, expected) do
    true = Repo.in_transaction?()
    Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774032)", [])

    with {:ok, config} <- configuration(source),
         ^expected <- Ecto.UUID.dump!(config.version) do
      {config.groups, config.material, config.controls, 2000, expected}
    else
      _ -> nil
    end
  end

  def revision(:installed) do
    case Mondek.NotificationPublication.active() do
      {id, _, _} -> id
      nil -> nil
    end
  end

  def revision(nil), do: nil

  def revision(source) do
    case configuration(source) do
      {:ok, config} -> Ecto.UUID.dump!(config.version)
      _ -> nil
    end
  end

  defp configuration(:installed), do: Mondek.NotificationPublication.configuration()

  defp configuration(source) do
    [{:current, {version, raw}}] = :ets.lookup(source, :current)
    config = Map.put(raw, :version, version)

    %{
      permissions: %{provider: %MapSet{}, audiences: audiences},
      material: material,
      controls: controls,
      groups: groups
    } = config

    true = is_map(audiences) and is_integer(material) and is_integer(controls) and is_list(groups)

    %{url: url, bearer_token: token, timeout_ms: timeout, profile: profile, provider_id: provider} =
      config

    true = is_binary(provider) and provider == profile.provider_id
    true = is_integer(timeout) and timeout in 1..2000
    true = is_binary(token) and Regex.match?(~r/\A[!-~]{1,2048}\z/, token)
    true = is_binary(url) and byte_size(url) <= 2048 and Regex.match?(~r/\A[!-~]+\z/, url)
    uri = URI.new!(url)
    true = is_binary(uri.host) and uri.host != "" and uri.port in 1..65535
    true = is_nil(uri.userinfo) and is_nil(uri.fragment)

    true =
      uri.scheme == "https" or (@test_build and uri.scheme == "http" and uri.host == "127.0.0.1")

    {:ok, config}
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp prepare(s, config) do
    NotificationProvider.prepare(
      s.menu,
      config.profile,
      s.permissions,
      s.evidence,
      NotificationScheduler.now(),
      s.deadline,
      eligible: s.eligible,
      ceiling: s.ceiling
    )
  end

  # Compare the same native facts, permissions and generations on both sides
  # of preparation and again after transport. Never accept a stale menu.
  defp snapshot(c, d, config) do
    true =
      c.live and not c.terminal and not c.done and c.revision == d.policy_revision and
        c.current.revision == c.revision

    if config[:revision] do
      true =
        config.revision == d.policy_revision and
          Ecto.UUID.dump!(config.version) == d.provider_revision
    else
      true = config.material == d.material and config.controls == d.controls
    end

    project = Mondek.NotificationChoiceGroup.compile!(c.project, config.groups)
    kind = if c.kind == "condition", do: :condition, else: :individual
    input = %{kind: kind, episode_id: d.episode, event_ids: [c.id], facts: c.evidence["facts"]}
    [set] = NotificationPartitions.plan(c.revision, project, project, [input], c.available)

    # Translate only the observation identifier. The full frozen level, pins,
    # grants and menu still have to match below.
    d =
      if kind == :individual and c.id != d.event do
        [old] = d.menu["fact_ids"]
        [fact] = c.evidence["facts"]
        new = fact["id"]

        frozen =
          d.menu
          |> Map.put("fact_ids", [new])
          |> Map.put("levels", %{new => Map.fetch!(d.menu["levels"], old)})
          |> Map.update!("support", fn [%{"fact" => ^old} = s] -> [%{s | "fact" => new}] end)
          |> Map.update!("covered_warning_ids", fn ids -> if old in ids, do: [new], else: [] end)

        %{d | menu: frozen}
      else
        d
      end

    menu =
      Enum.find(Mondek.NotificationOmission.menus(set), fn m ->
        m.id == d.menu["id"] and d.menu["fact_ids"] -- m.fact_ids == [] and
          (m.fact_ids -- d.menu["fact_ids"]) -- m.covered_warning_ids == []
      end)

    current = menu
    menu = Mondek.NotificationStagingWorker.pin(menu, config.groups)
    menu = NotificationSelection.remaining!(d.scope_id, menu)
    # The current event must still qualify every original contribution.
    # A join can confirm the same level but never expand the disclosure set.
    original = Map.new(d.menu["support"], &{&1["fact"], &1["pins"]})

    pinned =
      for {fact, level, pins} <- menu.support, Map.has_key?(original, fact) do
        prior = Map.fetch!(original, fact)
        true = MapSet.subset?(MapSet.new(prior), MapSet.new(pins))

        critical = fn xs ->
          Enum.any?(
            xs,
            &(&1["eligible"] == true and (&1["severity"] || level["severity"]) == "CRIT")
          )
        end

        true = critical.(prior) == critical.(pins)
        {fact, level, prior}
      end

    # Bind the ephemeral handles to this selection, not to the latest join.
    key = {{c.revision, kind, d.episode, [d.scope_id]}, menu.id, d.scope_id}

    menu = %{
      menu
      | key: key,
        support: pinned,
        fact_ids: d.menu["fact_ids"],
        covered_warning_ids: Enum.filter(menu.covered_warning_ids, &(&1 in d.menu["fact_ids"]))
    }

    support = for {f, _, pins} <- menu.support, do: %{fact: f, pins: pins}

    frozen =
      menu
      |> Map.delete(:key)
      |> Map.put(:support, support)
      |> Map.put(:levels, Map.take(set.levels, menu.fact_ids))

    true = Jason.decode!(Jason.encode!(frozen)) == d.menu

    # Capture updates the condition head before its staging job runs. Attach
    # only already covered actions, without creating or advancing a choice.
    if kind == :condition and c.id != d.event do
      Mondek.NotificationStagingWorker.inherit!(set, current, config.groups, d.scope_id)
    end

    claims =
      Repo.cached_query!(
        "SELECT fact,recipient,destination FROM notification_choice_claims WHERE event_id=$1 AND scope_id=$2",
        [Ecto.UUID.dump!(c.id), d.scope_id]
      ).rows

    for f <- current.fact_ids,
        a <- menu.fallback,
        do: true = [f, a.recipient, a.destination] in claims

    {permissions, evidence} =
      if config[:revision] do
        permissions = Mondek.NotificationPublication.authorize!(config, menu, c, current)

        local =
          Mondek.NotificationChoiceRevision.capture(
            c,
            %{menu | fallback: current.fallback, alternatives: current.alternatives},
            config
          )

        if Mondek.NotificationPublication.hash(local.consumed) != d.material_stamp,
          do: throw(:reassess)

        true = local.control == d.control_stamp

        true =
          Enum.all?(menu.support, fn {_, _, pins} ->
            Enum.all?(pins, fn p ->
              i = local.evidence.contributions[p["incident_id"]]
              i && not i.retired && i.generation == p["context_generation"]
            end)
          end)

        {permissions, local.evidence}
      else
        {config.permissions, fixture_evidence(c, config, support, menu)}
      end

    %{
      menu: menu,
      permissions: permissions,
      evidence: evidence,
      eligible: d.eligible,
      ceiling: d.ceiling,
      deadline: d.deadline
    }
  rescue
    _ in [
      ArgumentError,
      KeyError,
      MatchError,
      BadMapError,
      FunctionClauseError,
      Protocol.UndefinedError
    ] ->
      nil
  end

  defp fixture_evidence(c, config, support, menu) do
    pins = Enum.flat_map(support, & &1.pins)
    contributions = ContextEvaluation.contributions(pins)

    rows =
      if config.profile.context == %{} do
        %{}
      else
        audiences = NotificationProvider.review(menu, config.profile).audiences

        for p <- pins,
            r <- audiences,
            do: true = r in get_in(c.evidence, ["context_grants", p["id"]])

        streams = Enum.map(contributions, fn {_, v} -> v.stream_id end)
        ContextEvidence.current(streams, c.at) |> Map.new(&{{&1.stream_id, &1.key}, &1})
      end

    %{contributions: contributions, rows: rows}
  end

  defp start!(id, binding, version) do
    anchor = System.monotonic_time(:millisecond)

    case Repo.cached_query!(
           """
           UPDATE notification_selections SET provider_revision=$4,request_id=$2,started_at=clock_timestamp(),deadline=$3
           WHERE id=$1 AND outcome IS NULL AND started_at IS NULL AND (provider_revision IS NULL OR provider_revision=$4) AND $3<=deadline AND clock_timestamp()<$3
           RETURNING started_at
           """,
           [id, Ecto.UUID.dump!(binding.id), binding.deadline, Ecto.UUID.dump!(version)]
         ).rows do
      [[started]] -> {:send, anchor + DateTime.diff(binding.deadline, started, :millisecond)}
      _ -> nil
    end
  end

  defp request(id, source, config, snapshot, body, binding, expires) do
    remaining = min(config.timeout_ms, expires - System.monotonic_time(:millisecond))

    with true <- remaining > 0,
         {:ok, ^config} <- configuration(source),
         {:ok, bytes} <-
           Mondek.CorrelationDecisionHTTP.post(
             URI.new!(config.url),
             config.bearer_token,
             binding.id,
             body,
             remaining,
             1024,
             fn ->
               locked(id, fn c, d ->
                 d.request_id == binding.id and
                   snapshot(c, d, config) == %{snapshot | deadline: binding.deadline} and
                   configuration(source) == {:ok, config} and
                   DateTime.before?(NotificationScheduler.now(), d.deadline)
               end) == {:ok, true} and configuration(source) == {:ok, config}
             end
           ),
         {:ok, ^config} <- configuration(source),
         {:ok, votes, reason, _} <-
           NotificationProvider.reply(binding, bytes, NotificationScheduler.now()) do
      expected = %{snapshot | deadline: binding.deadline}

      locked(id, fn c, d ->
        if d.request_id == binding.id and snapshot(c, d, config) == expected and
             configuration(source) == {:ok, config} do
          NotificationSelection.choose!(id, Map.fetch!(votes, binding.key), reason)
        else
          NotificationSelection.choose!(id, nil, "changed")
        end
      end)
    else
      {:fallback, reason} ->
        release(id, to_string(reason), binding.id)

      _ ->
        release(
          id,
          if(configuration(source) == {:ok, config}, do: "unavailable", else: "removed"),
          binding.id
        )
    end
  end

  # Expiry can only restore the frozen baseline. Keep the native owner and
  # scope lock order but leave live qualification to the staging wake. No
  # provider answer, authorization or delivery is admitted by this path.
  def release(id, "timeout", :due) do
    Repo.transaction(fn ->
      case Repo.cached_query!(
             """
             SELECT w.kind,w.owner_id::text,w.evidence->>'assignment_id'
             FROM notification_selections d JOIN notification_decision_work w ON w.event_id=d.event_id
             WHERE d.id=$1 AND d.outcome IS NULL AND d.deadline<=statement_timestamp()
             """,
             [id]
           ).rows do
        [[kind, owner, assignment]] ->
          Mondek.NotificationDecisionControls.lock(kind, owner, %{"assignment_id" => assignment})
          NotificationSelection.expire!(id)

        [] ->
          :stale
      end
    end)
  end

  # A stalled initial call can time out alongside every other active call.
  # Avoid tying up the pool behind exclusive activation for work that can
  # only restore the baseline. Early failures and reassessments still need
  # the full live checks, including preservation of prior omissions.
  def release(id, "unavailable", request) when is_binary(request) do
    case Repo.cached_query!(
           """
           SELECT revision=0 AND deadline<=statement_timestamp()
           FROM notification_selections WHERE id=$1 AND request_id=$2 AND outcome IS NULL
           """,
           [id, Ecto.UUID.dump!(request)]
         ).rows do
      [[true]] -> release(id, "timeout", :due)
      [[false]] -> release_locked(id, "unavailable", request)
      [] -> {:ok, :stale}
    end
  end

  def release(id, reason, guard), do: release_locked(id, reason, guard)

  defp release_locked(id, reason, guard) do
    locked(id, fn c, d ->
      # A failed write or invalid reply can race a control or evidence change.
      reason =
        with true <- not is_nil(d.material_stamp) and guard == d.request_id,
             {:ok, config} <- configuration(:installed),
             nil <- snapshot(c, d, config) do
          "changed"
        else
          _ -> reason
        end

      if (guard == :waiting and is_nil(d.started_at)) or guard == d.request_id or
           (guard == :removed and
              (is_nil(d.material_stamp) or
                 Mondek.NotificationPublication.withdrawn?(d.provider_revision))),
         do: NotificationSelection.choose!(id, nil, reason)
    end)
  end

  defp locked(id, fun), do: locked(id, fun, 3)

  defp locked(id, fun, retries) do
    case attempt(id, fun) do
      {:error, :moved} when retries > 0 -> locked(id, fun, retries - 1)
      result -> result
    end
  end

  defp attempt(id, fun) do
    case Repo.cached_query!(
           """
           SELECT coalesce(h.event_id,d.event_id)::text,CASE WHEN d.material_stamp IS NOT NULL AND s.kind='individual' THEN s.id END FROM notification_selections d
           JOIN notification_choice_scopes s ON s.id=d.scope_id
           LEFT JOIN notification_condition_heads h ON s.kind='condition' AND h.owner_id=s.episode
           WHERE d.id=$1 AND d.outcome IS NULL
           """,
           [id]
         ).rows do
      [[event, scope]] ->
        event = if scope, do: Mondek.NotificationChoiceRevision.event(scope, event), else: event

        NotificationQualification.with_choice(event, fn c ->
          if c.kind == "condition" and
               Repo.cached_query!(
                 "SELECT FROM notification_condition_heads WHERE owner_id=$1 AND event_id<>$2",
                 [Ecto.UUID.dump!(c.owner), Ecto.UUID.dump!(c.id)]
               ).num_rows > 0,
             do: Repo.rollback(:moved)

          case Repo.cached_query!(
                 """
                 SELECT s.id,s.episode::text,s.ceiling,d.menu,d.deadline,d.eligible,d.material,d.controls,
                   d.policy_revision,d.started_at,d.request_id::text,d.event_id::text,d.provider_revision,d.material_stamp,d.control_stamp
                 FROM notification_choice_scopes s JOIN notification_selections d ON d.scope_id=s.id AND d.revision=s.revision
                 WHERE d.id=$1 AND d.outcome IS NULL FOR UPDATE OF s,d
                 """,
                 [id]
               ).rows do
            [
              [
                scope,
                episode,
                ceiling,
                menu,
                deadline,
                eligible,
                material,
                controls,
                policy,
                started,
                key,
                original_event,
                publication,
                material_stamp,
                control_stamp
              ]
            ] ->
              try do
                fun.(c, %{
                  event: original_event,
                  provider_revision: publication,
                  material_stamp: material_stamp,
                  control_stamp: control_stamp,
                  scope_id: scope,
                  episode: episode,
                  ceiling: ceiling,
                  menu: menu,
                  deadline: deadline,
                  eligible: eligible,
                  material: material,
                  controls: controls,
                  policy_revision: policy,
                  started_at: started,
                  request_id: key
                })
              catch
                :reassess ->
                  # Do not settle the old fallback before staging has a chance
                  # to supersede it. The original deadline remains enforceable.
                  Mondek.NotificationStagingWorker.enqueue!(c.id)
                  :reassess
              end

            [] ->
              :stale
          end
        end)

      [] ->
        {:ok, :stale}
    end
  end
end
