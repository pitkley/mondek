# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Application do
  use Application

  def start(_type, _args) do
    # Load report reduction code before opening the listener. The first
    # runner should not pay for module loading while holding write locks.
    Code.ensure_all_loaded!([
      Mondek.Conditions,
      Mondek.Correlations,
      Mondek.DeferredOutput,
      Mondek.FlapDelivery,
      Mondek.OutputContext,
      Mondek.OutputFlapping,
      Mondek.OutputSustain
    ])

    # Reject admission until every child, including the HTTP listener, has
    # started. A failed replacement must leave the previous generation live.
    Application.put_env(:mondek, :notification_generation, {-1, nil})

    children =
      [
        Mondek.Repo,
        Mondek.NotificationPolicyCache,
        Mondek.NotificationTransactions,
        Mondek.GatewayKeys,
        Supervisor.child_spec({Mondek.GatewayKeys, name: Mondek.CloudflareDiagnosticKeys},
          id: Mondek.CloudflareDiagnosticKeys
        ),
        Mondek.ConfigurationRepositoryBootstrap,
        {Phoenix.PubSub, name: Mondek.PubSub}
      ] ++
        if(Application.get_env(:mondek, :sweep_enabled, true),
          do: [Mondek.MaintenanceSchedules],
          else: []
        ) ++
        [
          Supervisor.child_spec({Oban, Application.fetch_env!(:mondek, Oban)},
            start: {__MODULE__, :start_oban, []}
          ),
          {Task.Supervisor, name: Mondek.NotificationProbeTasks, max_children: 1},
          Mondek.NotificationQueues,
          MondekWeb.Endpoint
        ] ++
        if(Application.get_env(:mondek, :sweep_enabled, true),
          do: [
            Mondek.Sweeper,
            Mondek.NotificationScheduler,
            Mondek.ContextExpiry,
            Mondek.RetentionSweeper
          ],
          else: []
        )

    dispatch =
      if Application.get_env(:mondek, :sweep_enabled, true),
        do: [{Mondek.NotificationDispatcher, source: :installed}],
        else: []

    Supervisor.start_link(children ++ dispatch ++ [Mondek.NotificationActivation],
      strategy: :one_for_one,
      name: Mondek.Supervisor
    )
  end

  @doc false
  def start_oban do
    Application.fetch_env!(:mondek, Oban)
    |> Mondek.NotificationQueues.oban_options()
    # Oban scopes local pause signals by node name, which otherwise defaults
    # to the same hostname for two overlapping controller processes.
    |> Keyword.put(:node, "mondek-" <> Ecto.UUID.generate())
    |> Oban.start_link()
  end

  def config_change(changed, _new, removed),
    do: MondekWeb.Endpoint.config_change(changed, removed)
end
