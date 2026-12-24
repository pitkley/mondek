# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.PartitionReport do
  @moduledoc false
  use GenServer

  @impl true
  def init(_options), do: {:ok, []}

  @impl true
  def handle_cast({:test_finished, test}, rows) do
    status = if is_nil(test.state), do: :passed, else: elem(test.state, 0)
    file = Path.relative_to_cwd(test.tags.file)
    {:noreply, [[file, test.module, test.name, status] | rows]}
  end

  def handle_cast({:suite_finished, _times}, rows) do
    File.write!(System.fetch_env!("MONDEK_PARTITION_REPORT"), Jason.encode!(rows))
    {:noreply, rows}
  end

  def handle_cast(_, rows), do: {:noreply, rows}
end
