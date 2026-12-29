# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationReplay do
  @moduledoc """
  Trusted synthetic snapshots only. No application, transport, persisted work
  or external provider. The fake sees the encoded request alone.
  """
  alias Mondek.{NotificationPartitions, NotificationProject, NotificationProvider}

  def run(manifest, fixtures) do
    project = NotificationProject.compile_preview!(manifest)
    interrupting = for r <- manifest["recipients"], d <- r["interrupting"] || [], do: {r["id"], d}

    Enum.map(fixtures, fn fixture ->
      unless is_integer(fixture.delay_ms) and fixture.delay_ms >= 0,
        do: raise(ArgumentError, "Invalid simulated delay")

      [plan] =
        plans =
        NotificationPartitions.plan(
          1,
          project,
          project,
          [fixture.event],
          MapSet.new(project.selected)
        )

      decisions = Enum.map(plan.decisions, &decide(&1, fixture))
      votes = Map.new(for %{vote: {key, value}} <- decisions, do: {key, value})
      [ordinary] = NotificationPartitions.resolve(plans, %{})
      [selected] = NotificationPartitions.resolve(plans, votes)
      baseline = actions(ordinary)
      chosen = actions(selected)
      failed = Enum.filter(chosen, fn {_, dest, _} -> dest in fixture.failed end)
      score = interruptions(ordinary.sends, selected.sends, interrupting, fixture)

      %{
        example: fixture.name,
        at: fixture.at,
        fallback: baseline,
        chosen: chosen,
        attribution:
          Enum.map(selected.sends, &Map.take(&1, [:recipient, :destination, :urgency, :fact_ids])),
        simulated_failures: failed,
        required_pages: fixture.required_pages,
        evidence_expired:
          Enum.any?(fixture.evidence.rows, fn {_, row} ->
            DateTime.compare(row.expires_at, fixture.at) != :gt
          end),
        decisions: Enum.map(decisions, &Map.delete(&1, :vote)),
        selections: Enum.map(selected.selections, &Map.take(&1, [:fact_ids, :id, :omissions])),
        avoided: score.avoided,
        added: score.added,
        missed: score.missed
      }
    end)
  end

  defp actions(result),
    do: Enum.sort(for s <- result.sends, do: {s.recipient, s.destination, s.urgency})

  # Count attempts per delivery path, but require coverage per fact.
  def interruptions(ordinary, selected, interrupting, fixture) do
    pages = fn sends ->
      for s <- sends,
          {s.recipient, s.destination} in interrupting,
          do: {s.recipient, s.destination}
    end

    baseline = pages.(ordinary)
    chosen = pages.(selected)

    covered =
      for s <- selected,
          {s.recipient, s.destination} in interrupting,
          s.destination not in fixture.failed,
          id <- s.fact_ids,
          into: MapSet.new(),
          do: {s.recipient, s.destination, id}

    missed = Enum.reject(fixture.required_pages, &MapSet.member?(covered, &1))
    missed_paths = for {r, d, _} <- missed, do: {r, d}

    %{
      avoided: Enum.reject(baseline -- chosen, &(&1 in missed_paths)),
      added: chosen -- baseline,
      missed: missed
    }
  end

  defp decide(menu, f) do
    case NotificationProvider.prepare(
           menu,
           f.profile,
           f.permissions,
           f.evidence,
           f.at,
           DateTime.add(f.at, 2)
         ) do
      {:ok, bytes, binding} ->
        req = Jason.decode!(bytes)
        check_disclosure!(req, menu, f)
        script = Map.get(f.scripts, {menu.group_ids, menu.fact_ids}, :abstain)
        reply = fake(req, script)
        arrival = DateTime.add(f.at, f.delay_ms, :millisecond)
        result = NotificationProvider.reply(binding, reply, arrival)

        audit = %{
          effects: Enum.map(req["outcomes"], &Map.delete(&1, "handle")),
          facts: req["facts"],
          calls: 1,
          groups: menu.group_ids,
          fact_ids: menu.fact_ids
        }

        case result do
          {:ok, vote, reason, omissions} ->
            Map.merge(audit, %{
              vote: {menu.key, Map.fetch!(vote, menu.key)},
              reason: reason,
              omissions: omissions
            })

          {:fallback, reason} ->
            Map.put(
              audit,
              :reason,
              if(DateTime.compare(arrival, binding.deadline) == :lt,
                do: reason,
                else: :reply_expired
              )
            )
        end

      {:fallback, reason} ->
        %{calls: 0, groups: menu.group_ids, fact_ids: menu.fact_ids, reason: reason}
    end
  end

  # Independent fixture oracle. Check the entire envelope, including implicit
  # disclosures, before passing anything to the fake. Never print rejected data.
  defp check_disclosure!(req, menu, f) do
    handles = Enum.map(req["outcomes"], & &1["handle"])
    ids = [req["request_id"] | handles]

    normalized =
      req
      |> Map.drop(~w(request_id fallback))
      |> Map.update!("outcomes", fn items -> Enum.map(items, &Map.delete(&1, "handle")) end)

    unless req["fallback"] == hd(handles) and Enum.uniq(ids) == ids and
             Enum.all?(ids, fn id -> Ecto.UUID.cast(id) == {:ok, id} end) and
             Map.get(f.disclosures, {menu.group_ids, menu.fact_ids}) == normalized,
           do: raise(ArgumentError, "Unapproved replay disclosure")
  end

  # Script by public effect, never by a private choice ID or option position.
  defp fake(req, script) do
    choice =
      case script do
        :page ->
          req["fallback"]

        :email ->
          handle(req, &(&1["send"] == ["email_backup"]))

        :defer ->
          handle(req, fn o ->
            o["send"] == [] and Enum.any?(o["omit"], &(&1["until"] != "material_change"))
          end)

        :silence ->
          handle(req, fn o ->
            o["send"] == [] and Enum.all?(o["omit"], &(&1["until"] == "material_change"))
          end)

        :abstain ->
          "abstain"

        :invalid ->
          "unknown"
      end

    reason =
      case script do
        :page -> "urgent"
        :silence -> "maintenance_expected"
        x when x in [:abstain, :invalid] -> "uncertain"
        _ -> "redundancy_available"
      end

    Jason.encode!(%{version: 1, request_id: req["request_id"], choice: choice, reason: reason})
  end

  defp handle(req, predicate) do
    case Enum.filter(req["outcomes"], predicate) do
      [outcome] -> outcome["handle"]
      _ -> "abstain"
    end
  end
end
