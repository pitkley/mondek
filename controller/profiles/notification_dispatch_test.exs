# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_inventory_fixture.exs", __DIR__)

if System.get_env("MONDEK_DISPATCH_INSTALLED") == "1" do
  nil = System.get_env("DATABASE_URL")
  "127.0.0.1" = Mondek.Repo.config()[:hostname]
  true = Regex.match?(~r/\Amondek_dispatch_profile[0-9]*\z/, Mondek.Repo.config()[:database])
end

defmodule NotificationDispatchProfile do
  use Mondek.DataCase, async: false
  alias Mondek.{ChoiceFixture, NotificationDispatch, NotificationDispatcher}

  defp additional(c, count) do
    version = NotificationDispatch.revision(c.source)

    ChoiceFixture.additional(count, fn event ->
      assert {:ok, [_]} = Mondek.ChoiceSource.stage(event, c.source, version)
    end)
  end

  defmodule Holder do
    use Oban.Worker
    @impl true
    def perform(_) do
      send(DispatchProfileOwner, {:busy, self()})

      receive do
        :done -> :ok
      after
        30000 -> :ok
      end
    end
  end

  # Sandbox auto-ownership pins a checkout to each long-lived worker.
  # Use normal production checkout semantics for this standalone profile.
  setup_all do
    if System.get_env("MONDEK_DISPATCH_INSTALLED") == "1" do
      {commit, 0} = System.cmd("git", ["rev-parse", "HEAD"])
      {changes, 0} = System.cmd("git", ["status", "--porcelain", "--", "."])
      [[version]] = Repo.query!("SHOW server_version").rows
      host = :crypto.hash(:sha256, to_string(:inet.gethostname() |> elem(1))) |> Base.encode16()

      IO.puts(
        "TRIAL " <>
          Jason.encode!(%{
            commit: String.trim(commit),
            clean: changes == "",
            database: Repo.config()[:database],
            postgres: version,
            host: host
          })
      )
    end

    original = Application.fetch_env!(:mondek, Repo)

    restart = fn config ->
      :ok = Supervisor.terminate_child(Mondek.Supervisor, Repo)
      Application.put_env(:mondek, Repo, config)
      {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, Repo)
    end

    on_exit(fn ->
      restart.(original)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    end)

    size =
      if System.get_env("MONDEK_DISPATCH_MIXED") == "1",
        do: Keyword.fetch!(original, :pool_size),
        else: 12

    restart.(Keyword.merge(original, pool: DBConnection.ConnectionPool, pool_size: size))
    :ok
  end

  defp context?, do: System.get_env("MONDEK_DISPATCH_CONTEXT") == "1"

  # Install after all synthetic outputs have been admitted. A later output
  # must never inherit an approval from the original inventory.
  defp prepare_install(dir, count, receiver, inventory \\ false) do
    Mondek.NotificationFanout.configure(dir, receiver)
    connect()
    ids = ChoiceFixture.assignments(count)
    if inventory, do: NotificationInventoryFixture.seed("pending", 4996 - count, context?())
    Mondek.NotificationComparisonFixture.install!()
    ChoiceFixture.private_provider(dir, 2000)

    manifest =
      Mondek.NotificationPolicy.snapshot!(1).manifest
      |> Map.put("version", 2)
      |> Map.put("choice_groups", [Map.put(ChoiceFixture.group(), "provider", "advisor")])

    assert {:ok, %{valid: true, review_token: token}} =
             Mondek.NotificationProjectPreview.review(%{"manifest" => manifest}, "operator")

    assert {:ok, 2} =
             Mondek.NotificationPolicy.install(
               manifest,
               token,
               Mondek.NotificationPolicy.active_revision!(),
               "operator",
               live: true
             )

    Mondek.NotificationPublication.restore()

    ids
  end

  defp installed(dir, count) do
    ids = prepare_install(dir, count, "https://example.invalid")

    ChoiceFixture.fire(ids, fn event ->
      assert {:ok, [_]} = Mondek.NotificationQualification.stage(event)
    end)

    assert [[^count]] =
             Repo.query!(
               "SELECT count(*) FROM notification_selections WHERE material_stamp IS NOT NULL"
             ).rows

    # The supervised dispatcher must reload from durable state on startup.
    :ets.delete(Mondek.NotificationPublication)
    :installed
  end

  @moduletag :tmp_dir
  @waves String.to_integer(System.get_env("MONDEK_DISPATCH_WAVES", "1"))
  @installed System.get_env("MONDEK_DISPATCH_INSTALLED") == "1"
  if @installed do
    defmodule Receiver do
      def init(owner), do: owner

      def call(conn, owner) do
        {:ok, _, conn} = Plug.Conn.read_body(conn)
        [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")

        case owner do
          {:mixed, pid} ->
            send(pid, {:arrived, conn.request_path, id, System.monotonic_time(:microsecond)})

          pid ->
            send(pid, {:arrived, conn.request_path, id, DateTime.utc_now()})
        end

        Plug.Conn.send_resp(conn, 204, "")
      end
    end

    if System.get_env("MONDEK_DISPATCH_MIXED") == "1" do
      alias Mondek.NotificationProjectPreview, as: Preview
      @tag :mixed
      @tag timeout: 120_000
      test "installed saturation during exclusive validation and delivery", %{tmp_dir: dir} do
        {manifest, plan, mounted} = mixed_plan(dir)

        # Observe lock waits and committed fallbacks without competing with controller work.
        observer =
          start_supervised!(
            {Postgrex,
             Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])}
          )

        stats = :ets.new(:mixed_timings, [:public, :duplicate_bag])

        :ok =
          :telemetry.attach_many(
            stats,
            [[:mondek, :repo, :query], [:oban, :job, :start], [:oban, :job, :stop]],
            &__MODULE__.mixed_measure/4,
            stats
          )

        on_exit(fn -> :telemetry.detach(stats) end)
        {deadline, providers, refusals, ready_ms} = saturate(observer)

        start_mixed_queues()

        {id, blocker, waiter} = contend(observer, deadline)

        review =
          Task.async(fn ->
            wait_until(deadline - 20_000)

            requested = now_us()

            assert {:ok, {begin, finish}} =
                     Mondek.NotificationActivation.exclusive(fn ->
                       begin = now_us()
                       Preview.verify_install!(plan.project, manifest, mounted, plan)
                       {begin, now_us()}
                     end)

            {requested, Process.delete(:gate_acquired), begin, finish, now_us(),
             Process.delete(:inventory_queries)}
          end)

        wait_until(deadline - 10_000)
        times = observe(deadline, %{}, observer)
        {blocked, released} = Task.await(waiter)
        {:ok, :ok} = Task.await(blocker)
        {requested, acquired, begin, finish, committed, reads} = Task.await(review)
        [health] = reads

        IO.puts(
          "OVERLAP " <>
            Jason.encode!(%{
              exclusive_ms: (committed - acquired) / 1000,
              begin_ms: (begin - deadline) / 1000,
              finish_ms: (finish - deadline) / 1000,
              blocked_ms: (blocked - deadline) / 1000
            })
        )

        assert deadline <= blocked and blocked < released and blocked < finish
        assert begin < deadline and deadline < finish
        for pid <- providers, do: send(pid, :invalid)

        arrivals = deliveries(deadline)

        groups = Enum.group_by(Map.values(times), &elem(&1, 0), &elem(&1, 1))
        assert length(groups.started) == 8 and length(groups.queued) == 32
        assert Enum.min(groups.started ++ groups.queued) >= 0

        {:queued, held_ms} = Map.fetch!(times, id)

        assert Enum.any?(times, fn {key, {_, lag}} ->
                 key != id and deadline + lag * 1000 < finish
               end)

        :ok = :telemetry.detach(stats)

        metrics =
          for key <- [:checkout, :lock, :scan],
              into: %{},
              do: {key, summary(Enum.map(:ets.lookup(stats, key), &elem(&1, 1)))}

        overlapping =
          Enum.count(:ets.lookup(stats, :delivery), fn {_, start, stop} ->
            start < finish and stop > begin
          end)

        assert overlapping > 0
        assert is_integer(acquired) and acquired <= begin

        stats = %{
          pool_size: Repo.config()[:pool_size],
          context: context?(),
          expiry: expiry_summary(stats, times, deadline),
          transport: Enum.frequencies_by(:ets.lookup(stats, :transport), &elem(&1, 1)),
          overlapping_jobs: overlapping,
          queries: metrics,
          held_ms: held_ms,
          acquisition_ms: (acquired - requested) / 1000,
          started: summary(groups.started),
          queued: summary(groups.queued),
          providers_ready_ms: ready_ms,
          refusal: summary(Map.values(refusals)),
          gate_ms: (committed - acquired) / 1000,
          verify_ms: (finish - begin) / 1000,
          inventory_ms: health.query,
          inventory_decode_ms: health.decode,
          owner_wait_ms: (released - blocked) / 1000,
          gate_start_ms: (acquired - deadline) / 1000,
          blocked_ms: (blocked - deadline) / 1000,
          drain_ms: (Enum.max(Enum.map(arrivals, &elem(&1, 2))) - deadline) / 1000,
          during_gate: Enum.count(arrivals, fn {_, _, at} -> at >= begin and at <= finish end)
        }

        IO.puts("MIXED " <> Jason.encode!(stats))

        misses =
          for key <- [:started, :queued, :refusal],
              stats[key].p95 > 250 or stats[key].max > 500,
              do: key

        assert [] == if(stats.gate_ms > 200, do: [:exclusive | misses], else: misses)
      end

      defp mixed_plan(dir) do
        pid =
          start_supervised!(
            Supervisor.child_spec(
              {Bandit, plug: {Receiver, {:mixed, self()}}, port: 0, ip: {127, 0, 0, 1}},
              id: :receiver
            )
          )

        {:ok, {_, port}} = ThousandIsland.listener_info(pid)
        ids = prepare_install(dir, 50, "http://127.0.0.1:#{port}", true)

        ChoiceFixture.fire(ids, fn event ->
          assert {:ok, [_]} = Mondek.NotificationQualification.stage(event)
        end)

        manifest = Mondek.NotificationPolicy.snapshot!(2).manifest
        {:ok, %{valid: true}, plan} = Preview.prepare_install(manifest, "operator")
        scopes = Mondek.NotificationReviewInventory.delegation_boundary(plan.project).scopes
        assert length(scopes) == 5000

        {pending, other} =
          Enum.split_with(scopes, &match?(%{source_urgency: %{pending: true}}, &1))

        assert length(pending) == 4946
        expected = if context?(), do: NotificationInventoryFixture.schemas(), else: {nil, nil}
        assert Enum.all?(pending, &(&1.schemas == expected))
        assert Enum.all?(other, &(&1.schemas in [nil, {nil, nil}]))

        mounted = Preview.mounted_file()

        {manifest, plan, mounted}
      end

      defp saturate(observer) do
        anchor = now_us()

        [[remaining]] =
          Repo.query!("""
          WITH start AS MATERIALIZED (SELECT clock_timestamp() AS t),
          aligned AS (UPDATE notification_selections SET eligible=t,deadline=t+interval '2 seconds'
            FROM start RETURNING deadline)
          SELECT extract(epoch FROM (min(deadline)-clock_timestamp()))::float8 FROM aligned
          """).rows

        deadline = anchor + round(remaining * 1_000_000)
        start_supervised!({NotificationDispatcher, source: :installed})
        watcher = Task.async(fn -> observe_refusals(anchor, 10, %{}, observer) end)

        providers =
          for _ <- 1..8 do
            assert_receive {:request, pid, body, _}, 1500
            {pid, body["request_id"]}
          end

        ready_ms = (now_us() - anchor) / 1000
        requests = Enum.map(providers, &elem(&1, 1))
        assert length(Enum.uniq(requests)) == 8

        assert Enum.sort(requests) ==
                 Repo.query!(
                   "SELECT request_id::text FROM notification_selections WHERE started_at IS NOT NULL"
                 ).rows
                 |> List.flatten()
                 |> Enum.sort()

        providers = Enum.map(providers, &elem(&1, 0))
        refusals = Task.await(watcher)

        assert [[8, 32, 10]] =
                 Repo.query!(
                   "SELECT count(started_at),count(*) FILTER(WHERE outcome IS NULL AND started_at IS NULL),count(*) FILTER(WHERE result='saturated') FROM notification_selections"
                 ).rows

        {deadline, providers, refusals, ready_ms}
      end

      defp start_mixed_queues() do
        opts =
          Mondek.NotificationQueues.oban_options(
            repo: Repo,
            name: MixedQueues,
            queues: [notifications: 4, notification_staging: 2, notification_staging_immediate: 1],
            plugins: [],
            peer: {Oban.Peers.Isolated, leader?: true}
          )

        start_supervised!({Oban, opts})
      end

      defp contend(observer, deadline) do
        parent = self()

        # Prefer an owner whose support receipt is settled. Only the independent
        # expiry path should wait without a shared activation lock.
        blocker =
          Task.async(fn ->
            wait_until(deadline - 250_000)

            [[id, owner]] =
              Repo.query!("""
              SELECT d.id,w.evidence->>'assignment_id'
              FROM notification_selections d
              JOIN notification_decision_work w ON w.event_id=d.event_id
              JOIN occurrences o ON o.projection->>'event'=d.event_id::text
              LEFT JOIN attempts a ON a.occurrence_id=o.id
              WHERE d.started_at IS NULL AND d.outcome IS NULL
                AND o.projection->>'destination'='b'
              ORDER BY (a.status='accepted') DESC NULLS LAST, d.id LIMIT 1
              """).rows

            Repo.transaction(fn ->
              assert Mondek.Monitoring.lock_assignment(owner)
              [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
              send(parent, {:locked, id, pid, now_us()})

              receive do
                :release -> :ok
              after
                1500 -> raise "missing owner release"
              end
            end)
          end)

        assert_receive {:locked, id, pid, locked}, 2000
        assert locked < deadline

        # Poll outside the transaction so pg_stat_activity snapshots stay fresh.
        waiter =
          Task.async(fn ->
            wait_until(deadline)

            assert Enum.any?(1..200, fn _ ->
                     Process.sleep(2)

                     Postgrex.query!(
                       observer,
                       """
                       SELECT 1 FROM pg_stat_activity a
                       WHERE datname=current_database() AND wait_event_type='Lock'
                         AND query LIKE '%assignments%' AND $1=ANY(pg_blocking_pids(a.pid))
                         AND NOT EXISTS (SELECT FROM pg_locks l WHERE l.pid=a.pid AND locktype='advisory' AND objid=774022)
                         AND EXISTS (SELECT FROM notification_selections WHERE id=$2 AND outcome IS NULL)
                       """,
                       [pid, id]
                     ).num_rows > 0
                   end)

            blocked = now_us()
            Process.sleep(40)
            send(blocker.pid, :release)
            {blocked, now_us()}
          end)

        {id, blocker, waiter}
      end

      defp deliveries(deadline) do
        arrivals =
          for _ <- 1..100 do
            assert_receive {:arrived, path, id, at}, 5000
            {path, id, at}
          end

        assert Enum.any?(1..200, fn _ ->
                 Process.sleep(20)

                 Repo.query!("SELECT 1 FROM oban_jobs WHERE state <> 'completed' LIMIT 1").num_rows ==
                   0
               end)

        refute_receive {:request, _, _, _}
        refute_receive {:arrived, _, _, _}
        assert Enum.any?(arrivals, fn {path, _, at} -> path == "/b" and at < deadline end)
        reconcile(arrivals)

        arrivals
      end

      def mixed_measure([:mondek, :repo, :query] = event, times, meta, stats) do
        if meta.query == "SELECT pg_advisory_xact_lock(774022)",
          do: Process.put(:gate_acquired, now_us())

        if Process.get(:gate_acquired) && meta.query =~ ~s(FROM "result_streams") do
          ms = %{query: milliseconds(times.query_time), decode: milliseconds(times.decode_time)}
          Process.put(:inventory_queries, [ms | Process.get(:inventory_queries, [])])
        end

        trace_expiry(meta, times, stats)
        measure(event, times, meta, stats)
      end

      def mixed_measure(
            [:oban, :job, event],
            _,
            %{job: %{worker: "Mondek.RoutedNotificationWorker"}},
            stats
          ) do
        case event do
          :start -> Process.put(:delivery_start, now_us())
          :stop -> :ets.insert(stats, {:delivery, Process.delete(:delivery_start), now_us()})
        end
      end

      def mixed_measure(_, _, _, _), do: :ok

      defp milliseconds(time), do: System.convert_time_unit(time, :native, :microsecond) / 1000

      defp trace_expiry(%{query: "begin"}, times, _) do
        Process.delete(:due_id)
        Process.delete(:expiry_id)

        Process.put(
          :expiry_begin,
          {now_us(), System.convert_time_unit(times[:queue_time] || 0, :native, :microsecond)}
        )
      end

      defp trace_expiry(%{query: "commit"}, _, stats) do
        if id = Process.delete(:expiry_id), do: :ets.insert(stats, {{:commit, id}, now_us()})
      end

      defp trace_expiry(meta, times, stats) do
        cond do
          meta.query =~ "SELECT revision=0 AND deadline<=statement_timestamp()" ->
            {:ok, %{rows: rows}} = meta.result

            path =
              case rows do
                [[true]] -> :due
                [[false]] -> :locked
                [] -> :stale
              end

            :ets.insert(stats, {:transport, path})

          meta.query =~ "AND deadline<=statement_timestamp() AND NOT" ->
            {:ok, %{rows: rows}} = meta.result
            at = now_us()

            for [id] <- rows,
                do: :ets.insert(stats, {{:scan_at, id}, {at, milliseconds(times.queue_time)}})

          meta.query =~ "d.deadline<=statement_timestamp()" and
              meta.query =~ "SELECT w.kind,w.owner_id::text" ->
            Process.put(:due_id, hd(meta.params))

          meta.query =~ "RETURNING dispositions,finished_at" and
              match?({:ok, %{num_rows: 1}}, meta.result) ->
            [id | _] = meta.params
            Process.put(:expiry_id, id)

            :ets.insert(
              stats,
              {{:begin, id}, Process.get(:expiry_begin), id == Process.get(:due_id)}
            )

          true ->
            :ok
        end
      end

      defp expiry_summary(stats, times, deadline) do
        rows =
          for {id, {:queued, lag}} <- times do
            [{_, {began, checkout}, due}] = :ets.lookup(stats, {:begin, id})
            [{_, committed}] = :ets.lookup(stats, {:commit, id})
            assert began <= committed

            # Staging can also finalize an overdue choice. Its transaction
            # doesn't start from the deadline scan, even if one raced it.
            pickup =
              if due do
                [{_, {scan, scan_checkout}}] = :ets.lookup(stats, {:scan_at, id})
                assert scan <= began

                %{
                  scan_checkout_ms: scan_checkout,
                  scan_ms: (scan - deadline) / 1000,
                  begin_ms: (began - scan) / 1000
                }
              else
                %{}
              end

            Map.merge(pickup, %{
              checkout_ms: checkout / 1000,
              transaction_ms: (committed - began) / 1000,
              observed_ms: lag - (committed - deadline) / 1000,
              lag_ms: lag
            })
          end

        phases =
          rows
          |> Enum.flat_map(&Map.to_list/1)
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Map.new(fn {key, values} -> {key, summary(values)} end)

        due = Enum.filter(rows, &Map.has_key?(&1, :scan_ms))
        assert due != []
        scans = Enum.uniq_by(due, & &1.scan_ms)

        phases =
          Map.merge(phases, %{
            other_writers: length(rows) - length(due),
            queued_scans: length(scans),
            scan_pool_total_ms: Enum.sum_by(scans, & &1.scan_checkout_ms)
          })

        # Select one actual observation at the nearest-rank p95, including ties.
        Map.put(phases, :at_p95, Enum.find(rows, &(&1.lag_ms == phases.lag_ms.p95)))
      end

      defp summary(values) do
        sorted = Enum.sort(values)

        [p50, p95, max] =
          for q <- [0.5, 0.95, 1], do: Enum.at(sorted, ceil(length(values) * q) - 1)

        %{count: length(values), p50: p50, p95: p95, max: max}
      end

      defp reconcile(arrivals) do
        assert [[100, 100, 100]] =
                 Repo.query!(
                   "SELECT count(*),count(DISTINCT occurrence_id), count(*) FILTER(WHERE status='accepted') FROM attempts"
                 ).rows

        assert [[50, 50]] =
                 Repo.query!(
                   "SELECT count(*), count(DISTINCT scope_id) FROM notification_choice_sends"
                 ).rows

        rows =
          Repo.query!("""
          SELECT d.id, o.projection->>'destination', o.id::text, c.selection_id IS NOT NULL
          FROM notification_selections d
          JOIN occurrences o ON o.projection->>'event'=d.event_id::text
          JOIN attempts a ON a.occurrence_id=o.id AND a.status='accepted'
          LEFT JOIN notification_choice_obligations c ON c.selection_id=d.id AND c.obligation_id=o.obligation_id
          WHERE d.outcome='fallback'
          """).rows

        by_selection = Enum.group_by(rows, &hd/1, fn [_, dest, _, choice] -> {dest, choice} end)
        assert map_size(by_selection) == 50
        for {_, pair} <- by_selection, do: assert(Enum.sort(pair) == [{"a", true}, {"b", false}])
        expected = for [_, dest, id, _] <- rows, do: {"/" <> dest, id}
        assert Enum.sort(expected) == Enum.sort(for {path, id, _} <- arrivals, do: {path, id})
      end

      defp now_us, do: System.monotonic_time(:microsecond)
      defp wait_until(t), do: Process.sleep(max(0, div(t - now_us(), 1000)))
    end

    @tag :spaced
    test "spaced installed Immediate releases reach the selected receiver", %{tmp_dir: dir} do
      pid =
        start_supervised!(
          Supervisor.child_spec({Bandit, plug: {Receiver, self()}, port: 0, ip: {127, 0, 0, 1}},
            id: :receiver
          )
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      ids = prepare_install(dir, 10, "http://127.0.0.1:#{port}")
      :ets.delete(Mondek.NotificationPublication)
      start_supervised!({NotificationDispatcher, source: :installed})

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(5)
               match?({:ok, _}, Mondek.NotificationPublication.configuration())
             end)

      opts =
        Mondek.NotificationQueues.oban_options(
          repo: Repo,
          name: SpacedQueues,
          queues: [notifications: 4, notification_staging: 2, notification_staging_immediate: 1],
          plugins: [],
          peer: {Oban.Peers.Isolated, leader?: true}
        )

      start_supervised!({Oban, opts})
      start = System.monotonic_time(:millisecond)

      samples =
        for {id, n} <- Enum.with_index(ids) do
          Process.sleep(max(0, start + 1000 * n - System.monotonic_time(:millisecond)))
          ChoiceFixture.fire([id], & &1)
          assert_receive {:request, provider, body, _}, 1500
          Process.sleep(50)
          send(provider, {:reply, 0})
          assert_receive {:arrived, "/a", occurrence, at}, 3000

          assert Enum.any?(1..100, fn _ ->
                   Process.sleep(2)

                   Repo.query!(
                     "SELECT 1 FROM attempts WHERE occurrence_id=$1 AND status='accepted'",
                     [Ecto.UUID.dump!(occurrence)]
                   ).num_rows == 1
                 end)

          [[released, attempt]] =
            Repo.query!(
              "SELECT d.finished_at, a.started_at FROM notification_selections d JOIN notification_choice_obligations o ON o.selection_id=d.id JOIN occurrences m ON m.obligation_id=o.obligation_id JOIN attempts a ON a.occurrence_id=m.id WHERE m.id=$2 AND d.request_id::text=$1 AND d.result='urgent' AND a.status='accepted'",
              [body["request_id"], Ecto.UUID.dump!(occurrence)]
            ).rows

          %{
            attempt_ms:
              NaiveDateTime.diff(attempt, DateTime.to_naive(released), :microsecond) / 1000,
            receiver_ms: DateTime.diff(at, released, :microsecond) / 1000
          }
        end

      support =
        for _ <- 1..10 do
          assert_receive {:arrived, "/b", id, _}, 1000
          id
        end

      assert length(Enum.uniq(support)) == 10
      refute_receive {:arrived, _, _, _}
      refute_receive {:request, _, _, _}

      assert [[20, 20, 20]] =
               Repo.query!(
                 "SELECT count(*), count(DISTINCT occurrence_id), count(*) FILTER(WHERE status='accepted') FROM attempts"
               ).rows

      assert [[10]] =
               Repo.query!("SELECT count(DISTINCT request_id) FROM notification_selections").rows

      IO.puts("SPACED " <> Jason.encode!(samples))
      assert Enum.all?(samples, &(&1.receiver_ms <= 250))
    end

    for wave <- 1..@waves, reply <- [:accepted, :invalid, :abstain, :outage] do
      @tag reply: reply, wave: wave
      test "installed #{reply} wave #{wave}", %{tmp_dir: dir, reply: reply, wave: n} do
        source = installed(dir, 8)

        Repo.query!(
          "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
        )

        start_supervised!({NotificationDispatcher, source: source})

        # Only one request competes for the omission lock in this mode.
        # The dedicated quota case below deliberately contends on it.
        replies =
          for i <- 1..8 do
            assert_receive {:request, pid, body, _}, 1500

            Task.async(fn ->
              if reply == :accepted, do: Process.sleep(50)
              start = System.monotonic_time(:microsecond)

              send(
                pid,
                if(reply == :accepted, do: {:reply, if(i == 1, do: 1, else: 0)}, else: reply)
              )

              {body["request_id"], start}
            end)
          end
          |> Task.await_many()
          |> Map.new()

        assert map_size(replies) == 8
        times = observe_replies(replies, %{}, "request_id::text")
        {omitted, sent} = if reply == :accepted, do: {1, 7}, else: {0, 8}

        assert [[^omitted]] =
                 Repo.query!("SELECT count(*) FROM notification_omissions WHERE state='waiting'").rows

        assert [[^sent]] = Repo.query!("SELECT count(*) FROM notification_choice_sends").rows

        if reply == :accepted do
          assert [[8]] =
                   Repo.query!(
                     "SELECT count(*) FROM notification_selections WHERE result='urgent'"
                   ).rows
        else
          expected =
            %{abstain: "abstained", invalid: "invalid_reply", outage: "unavailable"}[reply]

          assert [[^expected, 8]] =
                   Repo.query!(
                     "SELECT result,count(*) FROM notification_selections WHERE outcome='fallback' GROUP BY result"
                   ).rows
        end

        refute_receive {:request, _, _, _}

        silent =
          Repo.query!(
            "SELECT request_id::text FROM notification_selections WHERE outcome='silent'"
          ).rows
          |> List.flatten()

        assert length(silent) == omitted
        {silence, other} = Map.split(times, silent)

        IO.puts(
          "REPLY " <>
            Jason.encode!(%{
              wave: n,
              reply: reply,
              lag_ms: Map.values(other),
              silence_ms: Map.values(silence)
            })
        )

        assert Enum.max(Map.values(times)) <= 500
      end
    end

    for wave <- 1..@waves, failure <- [:connection, :withdrawal] do
      @tag failure: failure, wave: wave
      test "installed #{failure} wave #{wave}", %{tmp_dir: dir, failure: failure, wave: n} do
        installed(dir, 8)
        if failure == :connection, do: stop_supervised!(:private_provider)

        Repo.query!(
          "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
        )

        ids = Repo.query!("SELECT id FROM notification_selections").rows
        before_start = System.monotonic_time(:microsecond)
        start_supervised!({NotificationDispatcher, source: :installed})

        {start, result} =
          if failure == :withdrawal do
            for _ <- 1..8, do: assert_receive({:request, _, _, _}, 1500)

            assert {:ok, %{review_token: token}} =
                     Mondek.NotificationPublication.review_withdrawal("operator")

            anchor = System.monotonic_time(:microsecond)
            assert {:ok, _} = Mondek.NotificationPublication.withdraw(token, "operator")
            {anchor, "removed"}
          else
            {before_start, "unavailable"}
          end

        times = observe_replies(Map.new(ids, fn [id] -> {id, start} end), %{}, "id")

        assert [[^result, 8]] =
                 Repo.query!(
                   "SELECT result,count(*) FROM notification_selections WHERE outcome='fallback' AND started_at IS NOT NULL GROUP BY result"
                 ).rows

        assert [[8, 8]] =
                 Repo.query!(
                   "SELECT count(*), count(DISTINCT scope_id) FROM notification_choice_sends"
                 ).rows

        refute_receive {:request, _, _, _}
        IO.puts("REPLY " <> Jason.encode!(%{wave: n, reply: failure, lag_ms: Map.values(times)}))
        assert Enum.max(Map.values(times)) <= 500
      end
    end

    for wave <- 1..@waves do
      @tag restart: true, wave: wave
      test "restart with overdue installed choices #{wave}", %{tmp_dir: dir, wave: n} do
        installed(dir, 40)
        child = boot(dir)

        Repo.query!(
          "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
        )

        Port.command(child, "start\n")
        for _ <- 1..8, do: assert_receive({:request, _, _, _}, 1500)

        assert [[8, 32]] =
                 Repo.query!(
                   "SELECT count(started_at),count(*) FILTER(WHERE started_at IS NULL) FROM notification_selections WHERE outcome IS NULL AND deadline>clock_timestamp()"
                 ).rows

        Port.command(child, "crash\n")
        assert_receive {^child, {:exit_status, 137}}, 5000
        stopped = System.monotonic_time(:microsecond)

        [[wait]] =
          Repo.query!(
            "SELECT extract(epoch FROM max(deadline)-clock_timestamp())::float8 FROM notification_selections"
          ).rows

        Process.sleep(max(0, ceil(wait * 1000)))
        recovered = boot(dir)

        anchor = System.monotonic_time(:microsecond)

        [[overdue]] =
          Repo.query!(
            "SELECT extract(epoch FROM clock_timestamp()-min(deadline))::float8 FROM notification_selections WHERE outcome IS NULL"
          ).rows

        assert overdue > 0
        start = System.monotonic_time(:microsecond)
        Port.command(recovered, "start\n")
        times = observe(start, %{})
        refute_receive {:request, _, _, _}, 200

        assert [[40, 40]] =
                 Repo.query!(
                   "SELECT count(*),count(DISTINCT scope_id) FROM notification_choice_sends"
                 ).rows

        Port.command(recovered, "stop\n")
        assert_receive {^recovered, {:exit_status, 0}}, 5000
        # The child's successful startup fenced the original controller.
        :ignore = Mondek.NotificationActivation.start_link([])
        values = Enum.group_by(Map.values(times), &elem(&1, 0), &elem(&1, 1))

        IO.puts(
          "RESTART " <>
            Jason.encode!(%{
              wave: n,
              lag_ms: values,
              downtime_ms: (start - stopped) / 1000,
              overdue_ms: overdue * 1000 + (start - anchor) / 1000
            })
        )

        assert length(values.started) == 8 and length(values.queued) == 32
        for samples <- Map.values(values), do: assert(Enum.max(samples) <= 1000)
      end
    end

    if System.get_env("MONDEK_DISPATCH_RESTORE") == "1" do
      for control <- [:hold, :closure, :withdrawal] do
        @tag restore: true, control: control
        test "restart after #{control} with an unanswered provider call", %{
          tmp_dir: dir,
          control: control
        } do
          installed(dir, 1)

          [[event, assignment]] =
            Repo.query!(
              "SELECT d.event_id::text, w.evidence->>'assignment_id' FROM notification_selections d JOIN notification_decision_work w ON w.event_id=d.event_id"
            ).rows

          child = boot(dir)

          Repo.query!(
            "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
          )

          Port.command(child, "start\n")
          assert_receive {:request, _, _, _}, 1500
          Port.command(child, "crash\n")
          assert_receive {^child, {:exit_status, 137}}, 5000
          :ignore = Mondek.NotificationActivation.start_link([])

          case control do
            :hold ->
              i = Repo.one!(Mondek.Incident)

              assert {:ok, _} =
                       Mondek.Monitoring.acknowledge(
                         i.id,
                         %{
                           "mode" => "until_incident_ends",
                           "revision" => i.acknowledgement_revision,
                           "attention_revision" => i.attention_revision
                         },
                         "hold",
                         at()
                       )

            :closure ->
              assert disposition(ingest(measurement("OK", 2, %{"assignment_id" => assignment}))) ==
                       "current"

            :withdrawal ->
              assert {:ok, %{review_token: token}} =
                       Mondek.NotificationPublication.review_withdrawal("operator")

              assert {:ok, _} = Mondek.NotificationPublication.withdraw(token, "operator")
          end

          Repo.query!("UPDATE notification_selections SET deadline=now()")
          recovered = boot(dir)
          Port.command(recovered, "start\n")

          assert Enum.any?(1..150, fn _ ->
                   Process.sleep(10)

                   Repo.query!("SELECT 1 FROM notification_selections WHERE outcome IS NULL").num_rows ==
                     0
                 end)

          Port.command(recovered, "stop\n")
          assert_receive {^recovered, {:exit_status, 0}}, 5000
          :ignore = Mondek.NotificationActivation.start_link([])
          refute_receive {:request, _, _, _}
          assert {:ok, rows} = Mondek.NotificationQualification.stage(event)

          if control == :withdrawal do
            assert [["removed"]] = Repo.query!("SELECT result FROM notification_selections").rows
            assert Enum.count(rows, &(&1.destination == "webhook:a")) == 1
          else
            refute Enum.any?(rows, &(&1.destination == "webhook:a"))

            assert [[0]] =
                     Repo.query!("SELECT count(*) FROM occurrences WHERE destination='webhook:a'").rows
          end
        end
      end

      @tag :restore
      test "offline restore rewinds withdrawal and operators can reconcile before dispatch", %{
        tmp_dir: dir
      } do
        alias Mondek.NotificationPublication
        installed(dir, 2)
        [[id]] = Repo.query!("SELECT min(id) FROM notification_selections").rows

        assert {:ok, :ok} =
                 Repo.transaction(fn -> Mondek.NotificationSelection.choose!(id, "silent") end)

        {epoch, 2, _} = NotificationPublication.active()
        original = Repo.config()[:database]

        clone =
          "mondek_dispatch_profile" <>
            Integer.to_string(:binary.decode_unsigned(:crypto.strong_rand_bytes(10)))

        opts = Keyword.take(Repo.config(), [:hostname, :username, :password, :port])
        {:ok, admin} = Postgrex.start_link(Keyword.put(opts, :database, "postgres"))
        # A template copy requires a stopped writer and zero other sessions.
        oban = Oban.child_spec(Application.fetch_env!(:mondek, Oban)).id
        :ok = Supervisor.terminate_child(Mondek.Supervisor, oban)
        :ok = Supervisor.terminate_child(Mondek.Supervisor, Repo)

        try do
          assert [[0]] =
                   Postgrex.query!(
                     admin,
                     "SELECT count(*) FROM pg_stat_activity WHERE datname=$1",
                     [original]
                   ).rows

          Postgrex.query!(admin, "CREATE DATABASE " <> clone <> " TEMPLATE " <> original, [])
        after
          {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, Repo)
          {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, oban)
        end

        try do
          assert {:ok, %{review_token: token}} =
                   NotificationPublication.review_withdrawal("operator")

          assert {:ok, _} = NotificationPublication.withdraw(token, "operator")
          assert is_nil(NotificationPublication.active())
          child = boot(dir, clone)
          Port.command(child, "reconcile " <> Ecto.UUID.load!(epoch) <> "\n")
          assert_receive {^child, {:data, {:eol, "RECONCILED"}}}, 5000
          assert_receive {^child, {:exit_status, 0}}, 5000
          refute_receive {:request, _, _, _}
          assert is_nil(NotificationPublication.active())
        after
          Postgrex.query!(admin, "DROP DATABASE " <> clone, [])
          GenServer.stop(admin)
        end
      end
    end

    defp boot(dir, database \\ Repo.config()[:database]) do
      port =
        Port.open({:spawn_executable, System.find_executable("mix")}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:line, 4096},
          {:env,
           [
             {~c"MONDEK_TEST_DATABASE", String.to_charlist(database)},
             {~c"MONDEK_NOTIFICATION_CONFIG_FILE",
              String.to_charlist(Path.expand("receivers.json", dir))}
           ]},
          {:args,
           ["run", "--no-start", "--no-compile", "profiles/notification_dispatch_child.exs"]}
        ])

      receive do
        {^port, {:data, {:eol, "READY"}}} ->
          port

        {^port, {:exit_status, status}} ->
          flunk(
            "Dispatch child exited #{status}: #{inspect(Process.info(self(), :messages), limit: 40)}"
          )
      after
        15000 -> flunk("Dispatch child did not initialize")
      end
    end

    defp observe_replies(pending, times, _) when map_size(pending) == 0, do: times

    defp observe_replies(pending, times, key) do
      ids =
        Repo.query!("SELECT #{key} FROM notification_selections WHERE outcome IS NOT NULL").rows

      now = System.monotonic_time(:microsecond)
      assert now - Enum.min(Map.values(pending)) < 3_000_000

      times =
        for [id] <- ids, Map.has_key?(pending, id), reduce: times do
          acc -> Map.put(acc, id, (now - pending[id]) / 1000)
        end

      Process.sleep(2)
      observe_replies(Map.drop(pending, Map.keys(times)), times, key)
    end
  end

  test "eight simultaneous omission votes fall back under quota contention", %{tmp_dir: dir} do
    c = ChoiceFixture.dispatch(dir)
    additional(c, 7)

    Repo.query!(
      "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
    )

    start_supervised!({NotificationDispatcher, source: c.source})

    providers =
      for _ <- 1..8 do
        assert_receive {:request, pid, _, _}, 1500
        pid
      end

    # Hold the same quota lock on a ninth connection through all commits.
    # A worker waiting here would keep its native owner locked too.
    assert {:ok, times} =
             Repo.transaction(fn ->
               Repo.query!("SELECT pg_advisory_xact_lock(774031,hashtext($1))", [
                 Jason.encode!(["ops", "a"])
               ])

               start = System.monotonic_time(:microsecond)
               for pid <- providers, do: send(pid, {:reply, 1})
               observe_quota(start, %{})
             end)

    assert [[8]] = Repo.query!("SELECT count(*) FROM notification_choice_sends").rows
    assert [[0]] = Repo.query!("SELECT count(*) FROM notification_omissions").rows
    IO.puts("QUOTA " <> Jason.encode!(%{lag_ms: Map.values(times)}))
    assert Enum.max(Map.values(times)) <= 250
  end

  defp observe_quota(start, seen) do
    rows =
      Repo.query!(
        "SELECT id FROM notification_selections WHERE result='quota' AND outcome='fallback'"
      ).rows

    lag = (System.monotonic_time(:microsecond) - start) / 1000
    assert lag < 3000
    seen = Enum.reduce(rows, seen, fn [id], acc -> Map.put_new(acc, id, lag) end)

    if map_size(seen) == 8 do
      seen
    else
      Process.sleep(2)
      observe_quota(start, seen)
    end
  end

  for wave <- 1..@waves, excess <- if(@installed, do: [0, 10], else: [10]) do
    @tag wave: wave, excess: excess
    test "stalled staging wave #{wave} with #{excess} excess", %{
      tmp_dir: dir,
      wave: n,
      excess: excess
    } do
      population = 40 + excess
      Process.register(self(), DispatchProfileOwner)

      start_supervised!(
        {Oban,
         name: DispatchProfileQueues,
         repo: Repo,
         queues: [notification_staging: 2, notification_staging_immediate: 1],
         plugins: false}
      )

      holders =
        for queue <- [
              :notification_staging,
              :notification_staging,
              :notification_staging_immediate
            ] do
          Oban.insert!(DispatchProfileQueues, Holder.new(%{}, queue: queue))
          assert_receive {:busy, pid}, 3000
          pid
        end

      source =
        if @installed do
          installed(dir, population)
        else
          c = ChoiceFixture.dispatch(dir)
          additional(c, 49)
          c.source
        end

      stats = :ets.new(:timings, [:public, :duplicate_bag])
      :ok = :telemetry.attach(stats, [:mondek, :repo, :query], &__MODULE__.measure/4, stats)
      on_exit(fn -> :telemetry.detach(stats) end)

      observer =
        if excess > 0 do
          start_supervised!(
            {Postgrex,
             Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])}
          )
        end

      # Align all synthetic eligibility times before starting the supervisor.
      anchor = System.monotonic_time(:microsecond)

      [[remaining]] =
        Repo.query!("""
        WITH start AS MATERIALIZED (SELECT clock_timestamp() AS t),
        aligned AS (UPDATE notification_selections SET eligible=t,deadline=t+interval '2 seconds'
          FROM start RETURNING deadline)
        SELECT extract(epoch FROM (min(deadline)-clock_timestamp()))::float8 FROM aligned
        """).rows

      deadline = anchor + round(remaining * 1_000_000)
      start_supervised!({NotificationDispatcher, source: source})

      watcher =
        if observer, do: Task.async(fn -> observe_refusals(anchor, excess, %{}, observer) end)

      providers =
        for _ <- 1..8 do
          assert_receive {:request, pid, _, _}, 1500
          pid
        end

      ready_ms = (System.monotonic_time(:microsecond) - anchor) / 1000
      refusals = if watcher, do: Task.await(watcher), else: %{}

      assert [[8, 32, ^excess]] =
               Repo.query!("""
               SELECT count(started_at),count(*) FILTER(WHERE outcome IS NULL AND started_at IS NULL),
                 count(*) FILTER(WHERE result='saturated') FROM notification_selections
               """).rows

      assert System.monotonic_time(:microsecond) < deadline
      Process.sleep(max(0, div(deadline - System.monotonic_time(:microsecond), 1000) - 10))
      times = observe(deadline, %{})
      :ok = :telemetry.detach(stats)

      metrics =
        for key <- [:checkout, :lock, :scan], into: %{} do
          values = :ets.lookup(stats, key) |> Enum.map(&elem(&1, 1)) |> Enum.sort()
          count = length(values)
          assert count > 0

          {key,
           %{count: count, ms: for(p <- [0.5, 0.95, 1], do: Enum.at(values, ceil(count * p) - 1))}}
        end

      assert %{running: [_, _]} =
               Oban.check_queue(DispatchProfileQueues, queue: :notification_staging)

      assert %{running: [_]} =
               Oban.check_queue(DispatchProfileQueues, queue: :notification_staging_immediate)

      assert [[^population, ^population]] =
               Repo.query!(
                 "SELECT count(*),count(DISTINCT scope_id) FROM notification_choice_sends"
               ).rows

      for pid <- providers, do: send(pid, :invalid)
      refute_receive {:request, _, _, _}, 100
      stop_supervised!(NotificationDispatcher)
      for pid <- holders, do: send(pid, :done)
      stop_supervised!(DispatchProfileQueues)
      values = Enum.group_by(Map.values(times), &elem(&1, 0), &elem(&1, 1))

      IO.puts(
        "DISPATCH " <>
          Jason.encode!(%{
            wave: n,
            excess: excess,
            queries: metrics,
            providers_ready_ms: ready_ms,
            refusal_ms: Map.values(refusals),
            lag_ms: values
          })
      )

      assert length(values.started) == 8 and length(values.queued) == 32

      for samples <- Map.values(values) do
        assert Enum.max(samples) <= 500
        assert Enum.at(Enum.sort(samples), ceil(0.95 * length(samples)) - 1) <= 250
      end
    end
  end

  def measure(_, times, %{query: query}, stats) do
    store = fn key, time ->
      :ets.insert(stats, {key, System.convert_time_unit(time, :native, :microsecond) / 1000})
    end

    if times[:queue_time], do: store.(:checkout, times.queue_time)
    if String.contains?(query, "FOR UPDATE"), do: store.(:lock, times.query_time)

    if String.contains?(query, "SELECT id FROM notification_selections WHERE outcome IS NULL"),
      do: store.(:scan, times.query_time)
  end

  # Observe committed refusals concurrently. Waiting for all provider requests
  # first charged every refusal for the slowest unrelated HTTP startup.
  defp observe_refusals(_, count, seen, _) when map_size(seen) == count, do: seen

  defp observe_refusals(anchor, count, seen, observer) do
    rows =
      Postgrex.query!(
        observer,
        "SELECT id FROM notification_selections WHERE result='saturated'",
        []
      ).rows

    lag = (System.monotonic_time(:microsecond) - anchor) / 1000
    assert lag < 2000
    seen = Enum.reduce(rows, seen, fn [id], acc -> Map.put_new(acc, id, lag) end)
    Process.sleep(2)
    observe_refusals(anchor, count, seen, observer)
  end

  defp observe(deadline, seen, observer \\ nil) do
    sql =
      "SELECT id,started_at IS NOT NULL FROM notification_selections WHERE outcome='fallback' AND result<>'saturated'"

    rows = if observer, do: Postgrex.query!(observer, sql, []).rows, else: Repo.query!(sql).rows

    lag = (System.monotonic_time(:microsecond) - deadline) / 1000
    assert lag < 3000

    seen =
      Enum.reduce(rows, seen, fn [id, started], map ->
        Map.put_new(map, id, {if(started, do: :started, else: :queued), lag})
      end)

    if map_size(seen) == 40 do
      assert [[false, "timeout", 32], [true, "timeout", 8]] =
               Repo.query!(
                 "SELECT started_at IS NOT NULL, result,count(*) FROM notification_selections WHERE result IS DISTINCT FROM 'saturated' GROUP BY 1,2 ORDER BY 1,2"
               ).rows

      seen
    else
      Process.sleep(2)
      observe(deadline, seen, observer)
    end
  end
end
