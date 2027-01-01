# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ChoiceSource do
  @moduledoc false
  alias Mondek.{
    ContextEvaluation,
    ContextEvidence,
    NotificationDispatch,
    NotificationProvider,
    NotificationQualification,
    Repo
  }

  require Repo

  def new_source, do: {__MODULE__, :ets.new(__MODULE__, [:set, :protected])}

  def publish({__MODULE__, source}, config) do
    version = Ecto.UUID.generate()
    current = if config, do: Ecto.UUID.dump!(version)
    reconcile(fn -> current end, fn -> :ets.insert(source, {:current, {version, config}}) end)
  end

  def recover(source),
    do: reconcile(fn -> NotificationDispatch.revision(source) end, fn -> true end)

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

  def stage_choices(event, groups, material, controls, wait_ms \\ 2000) when wait_ms in 1..2000 do
    stage_with(event, fn -> {groups, material, controls, wait_ms, nil} end)
  end

  def stage(event, source, expected) when is_binary(expected) do
    stage_with(event, fn ->
      Repo.cached_query!("SELECT pg_advisory_xact_lock_shared(774032)", [])

      with {:ok, config} <- configuration(source), ^expected <- Ecto.UUID.dump!(config.version) do
        {config.groups, config.material, config.controls, 2000, expected}
      else
        _ -> nil
      end
    end)
  end

  defp stage_with(event, options) do
    NotificationQualification.with_choice(event, fn c ->
      unless c.kind in ~w(individual condition) and c.project == c.active,
        do: Repo.rollback(:ineligible)

      c = if choices = options.(), do: Map.put(c, :choices, choices), else: c
      NotificationQualification.stage_locked(c)
    end)
  end

  def configuration({__MODULE__, source}) do
    [{:current, {version, raw}}] = :ets.lookup(source, :current)
    config = Map.merge(raw, %{version: version, evidence: &evidence/4})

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
      uri.scheme == "https" or (uri.scheme == "http" and uri.host == "127.0.0.1")

    {:ok, config}
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp evidence(c, config, support, menu) do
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
end
