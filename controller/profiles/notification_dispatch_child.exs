# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Child of notification_dispatch_test.exs. Never accept a deployment database.
:test = Mix.env()
nil = System.get_env("DATABASE_URL")
alias Mondek.{Repo, NotificationDispatcher, NotificationScheduler, ContextExpiry}
true = Regex.match?(~r/\Amondek_dispatch_profile[0-9]*\z/, Repo.config()[:database])
"127.0.0.1" = Repo.config()[:hostname]

Application.put_env(
  :mondek,
  Repo,
  Keyword.merge(Repo.config(), pool: DBConnection.ConnectionPool, pool_size: 12)
)

{:ok, _} = Application.ensure_all_started(:mondek)
IO.puts("READY")

case IO.gets("") do
  "reconcile " <> expected ->
    alias Mondek.NotificationPublication
    :ok = NotificationPublication.restore()
    {:ok, config} = NotificationPublication.configuration()
    true = config.version == String.trim(expected)

    {:ok, %{review_token: token, work: %{pending: 1, no_reminder: 1}}} =
      NotificationPublication.review_withdrawal("operator")

    {:ok, _} = NotificationPublication.withdraw(token, "operator")
    nil = NotificationPublication.active()
    :ets.delete(NotificationPublication)
    {:ok, _} = NotificationDispatcher.start_link(source: :installed)

    true =
      Enum.any?(1..100, fn _ ->
        Process.sleep(10)

        Repo.query!("SELECT result FROM notification_selections WHERE result='removed'").num_rows ==
          1
      end)

    [[1]] = Repo.query!("SELECT count(*) FROM notification_omissions WHERE state='waiting'").rows
    [[1]] = Repo.query!("SELECT count(*) FROM notification_choice_sends").rows
    IO.puts("RECONCILED")

  "start\n" ->
    {:ok, _} = NotificationScheduler.start_link([])
    {:ok, _} = ContextExpiry.start_link([])
    {:ok, _} = NotificationDispatcher.start_link(source: :installed)

    case IO.gets("") do
      "crash\n" -> System.cmd("kill", ["-KILL", System.pid()])
      "stop\n" -> :ok
      :eof -> :ok
    end
end
