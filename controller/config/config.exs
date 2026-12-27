# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
import Config
config :mondek, ecto_repos: [Mondek.Repo]

config :mondek, MondekWeb.Endpoint,
  url: [host: "localhost"],
  adapter: MondekWeb.Listener,
  render_errors: [
    formats: [html: MondekWeb.ErrorHTML, json: MondekWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Mondek.PubSub,
  live_view: [signing_salt: "local-mondek"]

config :mondek, Oban,
  repo: Mondek.Repo,
  queues: [
    notifications: 4,
    notification_legacy: 2,
    notification_control: 1,
    notification_comparisons: 2,
    notification_staging: 2,
    notification_staging_immediate: 1,
    monitoring_staging: 1,
    monitoring_staging_immediate: 1,
    notification_cases: 1,
    correlations: 2,
    provider_decisions: 2
  ],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 86_400},
    # Outlive the worker's one-minute execution limit, including database work.
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(2)}
  ]

# Protocol numbers have at most 4096 digits, plus an optional minus sign.
config :jason, decoding_integer_digit_limit: 4097
config :phoenix, :json_library, Jason
config :logger, :console, format: "$time $metadata[$level] $message\n"
import_config "#{config_env()}.exs"
