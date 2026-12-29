# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Release do
  require Logger

  @doc "Validate pending group receipts on a stopped 0.0.19 database without migrating it."
  def check_group_receipts do
    Application.load(:mondek)

    {:ok, {:ok, :ok}, _} =
      Ecto.Migrator.with_repo(Mondek.Repo, fn repo ->
        repo.transaction(
          fn ->
            repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            Mondek.Upgrade.GroupReceipts.check!()
          end,
          timeout: :infinity
        )
      end)

    :ok
  end

  def migrate do
    Application.load(:mondek)

    {:ok, versions, _} =
      Ecto.Migrator.with_repo(Mondek.Repo, fn repo ->
        Ecto.Migrator.run(repo, :up, all: true, log: :debug)
      end)

    Logger.info("Database migrations complete: #{length(versions)} applied")
  end
end
