# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_replay_examples.exs", __DIR__)

rows = Mondek.NotificationReplayExamples.report()

for row <- rows do
  reasons = Enum.map(row.decisions, & &1.reason)

  IO.puts(
    :stderr,
    "#{row.example}  #{inspect(row.fallback)} → #{inspect(row.chosen)}  #{inspect(reasons)}  added=#{length(row.added)} expired=#{row.evidence_expired} failed=#{length(row.simulated_failures)} missed=#{length(row.missed)}"
  )
end

summary = %{
  snapshots: length(rows),
  calls: Enum.sum(for row <- rows, d <- row.decisions, do: d.calls),
  avoided: Enum.sum_by(rows, &length(&1.avoided)),
  added: Enum.sum_by(rows, &length(&1.added)),
  missed: Enum.sum_by(rows, &length(&1.missed)),
  simulated_failures: Enum.sum_by(rows, &length(&1.simulated_failures))
}

examples =
  for row <- rows do
    Enum.reduce(
      [:fallback, :chosen, :simulated_failures, :avoided, :added, :missed, :required_pages],
      row,
      fn key, acc ->
        Map.update!(acc, key, &Enum.map(&1, fn tuple -> Tuple.to_list(tuple) end))
      end
    )
  end

IO.puts(Jason.encode!(%{summary: summary, examples: examples}))
