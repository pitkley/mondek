# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_comparison.exs
defmodule NotificationComparisonProfile do
  @moduledoc """
  A fresh individual CRIT per sample, followed by observation and job replay.
  Manual Oban isolates SQL cost and queue age without transport or scheduler
  polling. Measure capture to worker entry on the database clock.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    Fixtures,
    NotificationActivation,
    NotificationComparison,
    NotificationDestinations,
    NotificationPolicy,
    NotificationPolicyFixture,
    NotificationProjectPreview,
    Occurrence,
    Repo
  }

  @samples 20

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    nil = Process.whereis(Repo)
    :manual = Application.fetch_env!(:mondek, Oban)[:testing]
    false = Application.fetch_env!(:mondek, :sweep_enabled)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)
    database = "mondek_comparison_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          Fixtures.seed_source_checks()
        end)

      configure(path, 1)
      {:ok, _} = Application.ensure_all_started(:mondek)
      :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.query/4, self())
      results = for count <- [1, 3, 16], do: measure(path, count)
      false = Repo.exists?(Attempt)
      IO.puts(Jason.encode!(%{samples_per_count: @samples, results: results}))
    after
      :telemetry.detach(__MODULE__)
      Application.stop(:mondek)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp configure(path, count) do
    ids = for i <- 1..count, do: "d" <> String.pad_leading(to_string(i), 2, "0")

    entries =
      for id <- ids, do: %{id: id, label: id, type: "webhook", url: "http://127.0.0.1:1/#{id}"}

    File.write!(path, Jason.encode!(%{revision: count, active: ids, destinations: entries}))
    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path)
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :webhook, config.webhook)
    ids
  end

  defp measure(path, count) do
    NotificationPolicyFixture.reset!()
    ids = configure(path, count)
    :ignore = NotificationActivation.start_link([])
    runner = Fixtures.control()["installation_id"]

    manifest = %{
      "version" => 1,
      "defaults" => %{"crit" => "immediate"},
      "recipients" => [
        %{"id" => "ops", "destinations" => ids, "interrupting" => ids, "fallback" => hd(ids)}
      ],
      "operator" => %{"recipient" => "ops", "destination" => hd(ids)},
      "mappings" => [
        %{
          "id" => "source",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "offline",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "page",
          "priority" => 1,
          "recipient" => "ops",
          "match" => %{"kind" => "health", "urgency" => "immediate"},
          "destinations" => ids
        }
      ]
    }

    {:ok, %{valid: true, review_token: token}} =
      NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 1} = NotificationPolicy.install(manifest, token, 0, "profile")
    {:ok, 0} = NotificationComparison.tick()
    sample(ids)
    samples = for _ <- 1..@samples, do: sample(ids)

    metrics =
      Map.new(Map.keys(hd(samples)), fn key ->
        values = Enum.sort(Enum.map(samples, &Map.fetch!(&1, key)))

        {key,
         %{
           min: hd(values),
           p95: Enum.at(values, ceil(@samples * 0.95) - 1),
           max: List.last(values)
         }}
      end)

    %{endpoints: count, metrics: metrics}
  end

  defp sample(ids) do
    {:ok, assignment} =
      Fixtures.create_source_fixture("python", "Comparison", %{
        "path" => "/",
        "warn_percent" => 80,
        "crit_percent" => 90
      })

    {:ok, _} = Fixtures.connect(%{"prepared" => %{assignment["id"] => 1}})
    report = Fixtures.measurement("CRIT", 1, %{"assignment_id" => assignment["id"]})
    expected_count = Repo.aggregate(Occurrence, :count) + length(ids)

    {"current", ingest} = count(fn -> Fixtures.disposition(Fixtures.ingest(report)) end)
    {{:ok, 1}, tick} = count(&NotificationComparison.tick/0)

    job =
      Repo.one!(
        from j in Oban.Job,
          where: j.worker == "Mondek.NotificationComparison",
          order_by: [desc: j.id],
          limit: 1
      )

    event = job.args["event_id"]

    [[age]] =
      Repo.query!(
        "SELECT extract(epoch FROM clock_timestamp()-dirty_at)::float8*1000 FROM notification_decision_work WHERE event_id=$1",
        [Ecto.UUID.dump!(event)]
      ).rows

    {:ok, worker} = count(fn -> NotificationComparison.perform(job) end)
    {"duplicate", duplicate} = count(fn -> Fixtures.disposition(Fixtures.ingest(report)) end)
    {:ok, replay} = count(fn -> NotificationComparison.perform(job) end)

    ^expected_count = Repo.aggregate(Occurrence, :count)
    {:ok, 0} = NotificationComparison.tick()

    %{
      legacy: legacy,
      comparison: [%{generation: 1, actions: [%{"destinations" => ^ids, "status" => "direct"}]}]
    } = NotificationComparison.report(event)

    ^ids = Enum.sort(Enum.map(legacy, & &1["destination_id"]))

    %{
      ingest_queries: ingest,
      tick_queries: tick,
      worker_queries: worker,
      duplicate_queries: duplicate,
      replay_queries: replay,
      queue_age_ms: Float.round(age, 3)
    }
  end

  def query(_, _, _, owner) when self() == owner do
    Process.put(__MODULE__, Process.get(__MODULE__, 0) + 1)
  end

  def query(_, _, _, _), do: :ok

  defp count(fun) do
    Process.delete(__MODULE__)
    result = fun.()
    queries = Process.delete(__MODULE__)
    true = is_integer(queries) and queries > 0
    {result, queries}
  end
end

NotificationComparisonProfile.run()
