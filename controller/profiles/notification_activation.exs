# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_activation.exs
Code.require_file("notification_ingestion.exs", __DIR__)

defmodule NotificationActivationProfile do
  @moduledoc """
  Compare admission of a revision writer with and without the advisory gate.
  Continuous 33 ms shared holders overlap real ingestion and held admission.
  Oban remains manual, with no external receiver calls. Use a disposable DB.
  """
  alias Mondek.{
    Attempt,
    Fixtures,
    Incident,
    NotificationActivation,
    NotificationDestinations,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationReviewInventory,
    NotificationWorker,
    Occurrence,
    Repo
  }

  @runs 8

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    nil = Process.whereis(Repo)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)
    database = "mondek_activation_" <> String.replace(Ecto.UUID.generate(), "-", "")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool, pool_size: 16)

    Application.put_env(:mondek, Repo, config)
    configure_receiver!(database)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          Fixtures.seed_source_checks()
        end)

      {:ok, _} = Application.ensure_all_started(:mondek)
      {:ok, _} = Fixtures.connect()
      "current" = Fixtures.disposition(Fixtures.ingest(Fixtures.measurement("CRIT")))
      notice = Repo.one!(Occurrence)
      incident = Repo.one!(Incident)

      {:ok, _} =
        Mondek.Monitoring.acknowledge(
          incident.id,
          %{
            "mode" => "until_incident_ends",
            "revision" => incident.acknowledgement_revision,
            "attention_revision" => incident.attention_revision
          },
          "profile",
          Fixtures.at()
        )

      results =
        for count <- [4, 8] do
          baseline = measure(:row, count, notice.id)
          gated = measure(:advisory, count, notice.id)
          installed = measure(:install, count, notice.id)
          delta = installed.ingestion_p95_ms - baseline.ingestion_p95_ms

          %{
            readers: count,
            row_only: baseline,
            advisory_first: gated,
            policy_install: installed,
            added_ingestion_p95_ms: delta,
            passed:
              delta < 100 and gated.ingestion_p95_ms - baseline.ingestion_p95_ms < 100 and
                gated.timeouts == 0 and Enum.max(gated.wait_ms) < 250
          }
        end

      false = Repo.exists?(Attempt)
      IO.puts(Jason.encode!(%{hold_ms: 33, writers: @runs, results: results}))
      true = Enum.all?(results, & &1.passed)
    after
      Application.stop(:mondek)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp measure(mode, count, id) do
    ingestion = NotificationIngestion.start()

    admission =
      repeat(fn ->
        {:ok, {:gated, _}} = NotificationWorker.begin_attempt(id, Fixtures.at())
        Process.sleep(10)
      end)

    readers =
      for _ <- 1..count do
        task =
          repeat(fn ->
            {:ok, _} =
              Repo.transaction(fn ->
                case mode do
                  :row ->
                    Repo.query!(
                      "SELECT generation,file_revision FROM notification_activation FOR SHARE"
                    )

                  _ ->
                    NotificationActivation.lock!()
                end

                Repo.query!("SELECT pg_sleep(0.033)")
              end)
          end)

        Process.sleep(div(33, count))
        task
      end

    try do
      times =
        for _ <- 1..@runs do
          Process.sleep(260)
          prepared = if mode == :install, do: prepare!(), else: mode
          started = System.monotonic_time(:microsecond)

          case write(prepared) do
            {:ok, acquired} -> (acquired - started) / 1000
            {:error, :activation_timeout} -> nil
          end
        end

      %{errors: 0, requests: n, p95_latency_ms: p95} = NotificationIngestion.stop(ingestion)

      %{
        if(mode == :install, do: :install_ms, else: :wait_ms) => Enum.reject(times, &is_nil/1),
        timeouts: Enum.count(times, &is_nil/1),
        ingestion_p95_ms: p95,
        ingestions: n
      }
    after
      for task <- [admission | readers], do: send(task.pid, :stop)
      for task <- [admission | readers], do: Task.await(task)
    end
  end

  defp repeat(fun), do: Task.async(fn -> loop(fun) end)

  defp loop(fun) do
    receive do
      :stop -> :ok
    after
      0 ->
        fun.()
        loop(fun)
    end
  end

  defp configure_receiver!(database) do
    path = Path.join(System.tmp_dir!(), database <> ".json")
    endpoint = %{type: "webhook", id: "local", label: "Local", url: "http://127.0.0.1:1/unused"}

    File.write!(
      path,
      Jason.encode!(%{active: ["local"], revision: 1, destinations: [endpoint]}),
      [:exclusive]
    )

    try do
      File.chmod!(path, 0o600)
      file = NotificationDestinations.load!(path)
      Application.put_env(:mondek, :notification_destinations, file)
      Application.put_env(:mondek, :webhook, file.webhook)
      Application.put_env(:mondek, :notification_adapter, :webhook)
    after
      File.rm!(path)
    end
  end

  defp prepare! do
    inventory = NotificationReviewInventory.boundary()

    mappings =
      inventory.scopes
      |> Enum.map(&Map.take(&1.selector, ~w(kind runner_id source_id coverage_source_id)))
      |> Enum.uniq()
      |> Enum.with_index(fn match, i ->
        %{"id" => "m#{i}", "recipient" => "ops", "match" => match}
      end)

    manifest = %{
      "version" => 1,
      "defaults" => %{
        "warn" => if(rem(inventory.revision, 2) == 0, do: "routine", else: "unspecified")
      },
      "recipients" => [%{"id" => "ops", "destinations" => ["local"], "fallback" => "local"}],
      "operator" => %{"recipient" => "ops", "destination" => "local"},
      "mappings" => mappings,
      "routes" => []
    }

    {:ok, %{valid: true, review_token: token}} =
      NotificationProjectPreview.review(%{"manifest" => manifest})

    {manifest, token, inventory.revision}
  end

  defp write({manifest, token, revision}) do
    expected = revision + 1
    {:ok, ^expected} = NotificationPolicy.install(manifest, token, revision, "contention profile")
    {:ok, System.monotonic_time(:microsecond)}
  end

  defp write(:advisory), do: NotificationActivation.exclusive(&revise/0)

  defp write(:row) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL statement_timeout = '1750ms'")
      Repo.query!("SELECT generation,file_revision FROM notification_activation FOR UPDATE")
      revise()
    end)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :query_canceled,
        do: {:error, :activation_timeout},
        else: reraise(error, __STACKTRACE__)
  end

  # Simulate the short pointer write after validation, preserving startup generation.
  defp revise do
    acquired = System.monotonic_time(:microsecond)
    Repo.query!("UPDATE notification_activation SET generation=generation")
    acquired
  end
end

NotificationActivationProfile.run()
