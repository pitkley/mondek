# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextEvidence do
  @moduledoc """
  Current output evidence and its independently durable material boundaries.
  Writers already own the stream's assignment and applicable condition locks in
  the enclosing transaction. The current row doubles as the replaceable timer.
  """
  use Ecto.Schema
  import Ecto.Query
  alias Mondek.{Monitoring, Repo}
  require Repo

  @primary_key false
  schema "output_context_evidence" do
    field :stream_id, Ecto.UUID, primary_key: true
    field :key, :string, primary_key: true
    field :generation, :integer
    field :schema_fingerprint, :string
    field :observation_id, Ecto.UUID
    field :sequence, :integer
    # Source watermark, preserved across invalidations on source-time regression.
    field :source_at, :utc_datetime_usec
    field :value, :string
    field :expires_at, :utc_datetime_usec
    field :version, :integer
    field :material_revision, :integer
  end

  defmodule Transition do
    use Ecto.Schema

    schema "output_context_transitions" do
      field :stream_id, Ecto.UUID
      field :key, :string
      field :generation, :integer
      field :schema_fingerprint, :string
      field :observation_id, Ecto.UUID
      field :version, :integer
      field :material_revision, :integer
      field :kind, :string
      field :previous_value, :string
      field :value, :string
      field :effective_at, :utc_datetime_usec
      field :recorded_at, :utc_datetime_usec
    end
  end

  def now! do
    [[now]] = Repo.cached_query!("SELECT clock_timestamp()").rows
    now
  end

  # Select only the admitted schema for this output, even for large shared
  # incidents. Do not retain source-defined fields in the frozen route input.
  defmacro context_schema(definition, key) do
    quote do
      fragment(
        """
        CASE WHEN ?->'context_admitted' = 'true'::jsonb THEN
          (SELECT output->'context' FROM jsonb_array_elements(?->'outputs') AS output
           WHERE output->>'key' = ?)
        END
        """,
        unquote(definition),
        unquote(definition),
        unquote(key)
      )
    end
  end

  def fingerprint(schema) do
    :crypto.hash(:sha256, :erlang.term_to_binary(schema, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  def current([], _), do: []

  def current(ids, now) do
    Repo.all(from e in __MODULE__, where: e.stream_id in ^ids)
    |> Enum.map(fn e -> if due?(e, now), do: %{e | value: nil}, else: e end)
  end

  @doc "Apply all declared outputs in one read, one upsert and one transition batch."
  def observe_all!(streams, observation, definition, freshness, now) do
    outputs = Map.new(definition["outputs"], &{&1["key"], &1})
    results = Map.new(observation.payload["results"], &{&1["key"], &1})

    inputs =
      for stream <- streams,
          %{"context" => schema} <- [outputs[stream.result_key]] do
        {stream.id, results[stream.result_key], schema}
      end

    apply_observation!(inputs, observation, freshness, now)
  end

  defp apply_observation!([], _, _, _), do: []

  defp apply_observation!(_, %{disposition: disposition}, _, _) when disposition != "current",
    do: []

  defp apply_observation!(inputs, observation, freshness, now) do
    rows = locked(Enum.map(inputs, &elem(&1, 0))) |> Repo.all()
    # Existing boundaries win before even an equivalent refresh at equality.
    {current, pending} = reduce_due(rows, now)
    prior = Map.new(current, &{{&1.stream_id, &1.key}, &1})

    expired =
      Map.new(pending, fn e ->
        id = {e.stream_id, e.key}
        {id, Map.fetch!(prior, id)}
      end)

    {changes, transitions} =
      Enum.reduce(inputs, {expired, []}, fn input, acc ->
        reduce_output(input, observation, freshness, now, prior, acc)
      end)

    save!(Map.values(changes))
    record!(pending ++ transitions)
  end

  defp reduce_output({stream_id, result, schema}, observation, freshness, now, prior, acc) do
    source =
      if result["source_at"],
        do: Monitoring.parse!(result["source_at"]),
        else: observation.evaluated_at

    fingerprint = fingerprint(schema)

    Enum.reduce(schema, acc, fn {key, field}, {updates, events} ->
      entry = get_in(result, ["context", key])
      id = {stream_id, key}
      old = prior[id]

      if applicable?(result, entry, old, observation, source, now) do
        row = %__MODULE__{
          stream_id: stream_id,
          key: key,
          generation: observation.generation,
          schema_fingerprint: fingerprint,
          observation_id: observation.id,
          sequence: observation.sequence,
          source_at: source,
          version: observation.sequence,
          material_revision: if(old, do: old.material_revision, else: 0)
        }

        row = measure(row, old, entry, field, freshness, now)
        before = if old, do: old.value

        if material?(before, row.value, field) do
          row = advance(row)
          {Map.put(updates, id, row), [transition(row, before, "measurement", now, now) | events]}
        else
          {Map.put(updates, id, row), events}
        end
      else
        {updates, events}
      end
    end)
  end

  defp applicable?(result, entry, old, observation, source, now) do
    not is_nil(result) and is_nil(result["deferral"]) and
      (entry != nil or result["health"] != "UNKNOWN") and
      (is_nil(old) or
         (old.generation == observation.generation and old.sequence < observation.sequence)) and
      DateTime.diff(source, now, :microsecond) <= 2_000_000
  end

  defp measure(row, old, entry, field, freshness, now) do
    cond do
      old && DateTime.before?(row.source_at, old.source_at) ->
        %{row | source_at: old.source_at}

      is_nil(entry) ->
        row

      true ->
        until =
          Enum.min(
            [
              Monitoring.parse!(entry["valid_until"]),
              DateTime.add(row.source_at, field["max_age_seconds"]),
              DateTime.add(row.source_at, ceil(freshness * 1_000_000), :microsecond)
            ],
            DateTime
          )

        if DateTime.after?(until, now),
          do: %{
            row
            | value: entry["value"],
              expires_at: %{until | microsecond: {elem(until.microsecond, 0), 6}}
          },
          else: row
    end
  end

  defp material?(same, same, _), do: false
  defp material?(nil, _, _), do: true
  defp material?(_, nil, _), do: true
  defp material?(before, value, field), do: [before, value] in field["transitions"]

  def expire!([], _), do: []

  def expire!(ids, now) do
    rows = Repo.all(from e in locked(ids), where: e.expires_at <= ^now)
    {updates, transitions} = reduce_due(rows, now)
    save!(updates)
    record!(transitions)
  end

  def invalidate!([], _), do: []

  def invalidate!(ids, now) do
    {_, rows} = Repo.delete_all(from e in __MODULE__, where: e.stream_id in ^ids, select: e)
    {current, pending} = reduce_due(rows, now)

    invalid =
      for e <- current,
          e.value != nil,
          do: transition(advance(%{e | value: nil}), e.value, "invalidated", now, now)

    record!(pending ++ invalid)
  end

  defp locked(ids),
    do:
      from(e in __MODULE__,
        where: e.stream_id in ^ids,
        order_by: [e.stream_id, e.key],
        lock: "FOR UPDATE"
      )

  defp due?(e, now), do: not is_nil(e.expires_at) and not DateTime.after?(e.expires_at, now)
  defp advance(e), do: %{e | material_revision: e.material_revision + 1}

  defp reduce_due(rows, now) do
    Enum.map_reduce(rows, [], fn e, acc ->
      if due?(e, now) do
        cleared = advance(%{e | value: nil, expires_at: nil})
        {cleared, [transition(cleared, e.value, "expired", e.expires_at, now) | acc]}
      else
        {e, acc}
      end
    end)
  end

  defp transition(row, previous, kind, at, now) do
    Map.take(row, [
      :stream_id,
      :key,
      :generation,
      :schema_fingerprint,
      :observation_id,
      :version,
      :material_revision,
      :value
    ])
    |> Map.merge(%{kind: kind, previous_value: previous, effective_at: at, recorded_at: now})
  end

  defp save!(rows) do
    for batch <- Enum.chunk_every(rows, 2000) do
      Repo.insert_all(__MODULE__, Enum.map(batch, &Map.take(&1, __schema__(:fields))),
        on_conflict: {:replace_all_except, [:stream_id, :key]},
        conflict_target: [:stream_id, :key]
      )
    end
  end

  defp record!([]), do: []

  defp record!(changes) do
    inserted =
      Enum.flat_map(Enum.chunk_every(changes, 2000), fn batch ->
        {_, rows} = Repo.insert_all(Transition, batch, returning: true)
        rows
      end)

    # Bound history even if a publisher changes the key names every generation.
    ids = inserted |> Enum.map(& &1.stream_id) |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1)

    Repo.cached_query!(
      """
      DELETE FROM output_context_transitions WHERE id IN (
        SELECT id FROM (
          SELECT id, row_number() OVER (PARTITION BY stream_id, key ORDER BY id DESC) AS per_key,
            row_number() OVER (PARTITION BY stream_id ORDER BY id DESC) AS per_stream
          FROM output_context_transitions WHERE stream_id = ANY($1::uuid[])
        ) ranked WHERE per_key > 64 OR per_stream > 512
      )
      """,
      [ids]
    )

    inserted
  end
end
