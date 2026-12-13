# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.FlappingPolicy do
  @moduledoc "Installation-wide notification behavior for flapping results."
  import Ecto.Query
  alias Mondek.Repo

  @modes ~w(suppress_repeats observe notify)

  def current do
    Repo.one(from p in "flapping_policy", select: %{mode: p.mode, revision: p.revision}) ||
      %{mode: "suppress_repeats", revision: 0}
  end

  def mode, do: current().mode

  # The first edit and subsequent edits both compare against the reviewed revision.
  def save(mode, 0) when mode in @modes do
    Repo.insert_all("flapping_policy", [%{id: 1, mode: mode, revision: 1}], on_conflict: :nothing)
    |> result()
  end

  def save(mode, revision) when mode in @modes and is_integer(revision) and revision > 0 do
    Repo.update_all(from(p in "flapping_policy", where: p.revision == ^revision),
      set: [mode: mode],
      inc: [revision: 1]
    )
    |> result()
  end

  def save(_, _), do: {:error, :invalid}

  defp result({1, _}), do: :ok
  defp result({0, _}), do: {:error, :stale}
end
