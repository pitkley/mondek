# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProjection do
  @moduledoc """
  Closed disclosure format for isolated recipient qualification. Each message
  concerns one native fact. Its contributors are selected by the live action
  from frozen evidence. Never copy a legacy payload, incident-wide aggregate,
  user-authored label, link or template into this document.

  The version fixes the projection of every field. The caller must separately
  check live support and endpoint ownership under the admission locks.
  """

  alias Mondek.{NotificationProject, NotificationRestrictions, NotificationRoute}

  @health ~w(kind runner_id source_id check_key output_key)
  @open ~w(firing update support interruption flapping_started flapping_ended flapping_recovery)
  @terminal ~w(resolved closure withdrawal measured_recovery monitoring_restored flapping_recovery flapping_ended)
  @max_sources 5_000
  @max_manifest 1_048_576
  @max_body 262_144

  @doc "Project exactly the eligible supporters of a direct decision."
  def project(
        %{"facts" => facts} = evidence,
        %{
          "status" => "direct",
          "fact_id" => id,
          "recipient" => recipient,
          "supporter_ids" => [_ | _] = ids
        } = action
      ) do
    boundary = evidence["boundary"] || %{}
    purpose = boundary["kind"] || evidence["purpose"]
    wanted = MapSet.new(ids)

    with true <- purpose in @open and is_binary(id) and is_binary(recipient),
         %{"supporters" => sources} = fact <- Enum.find(facts, &(&1["id"] == id)),
         selected = Enum.filter(sources, &MapSet.member?(wanted, &1["id"])),
         true <-
           Enum.all?(
             selected,
             &(&1["eligible"] != false and recipient not in (&1["denied"] || []))
           ),
         contributors =
           selected |> Enum.map(&contributor/1) |> Enum.uniq() |> Enum.sort_by(& &1["id"]),
         true <- Enum.map(contributors, & &1["id"]) == Enum.sort(ids) do
      impacts =
        [fact["impact_key"] | Enum.map(selected, & &1["impact_key"])]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()

      freeze(%{
        "version" => 1,
        "recipient" => recipient,
        "fact_id" => id,
        "purpose" => purpose,
        "flap_event" => boundary["flap_event"],
        "contributors" => contributors,
        "health" => action["severity"] || fact["severity"],
        "impacts" => impacts,
        "urgency" => get_in(action, ["preference", "urgency"])
      })
    else
      _ -> {:error, :unknown_provenance}
    end
  end

  def project(_, _), do: {:error, :unknown_provenance}

  defp contributor(%{"id" => id, "selector" => %{"kind" => kind} = selector}) do
    fields =
      case kind do
        "health" -> @health
        "runner" -> ~w(kind runner_id)
        "coverage" -> ~w(kind coverage_source_id)
        _ -> []
      end

    %{"id" => id, "selector" => Map.take(selector, fields)}
  end

  defp contributor(_), do: %{}

  @doc "Recheck the whole frozen disclosure against the active project and restrictions."
  def permitted?(manifest, project, recipient, restrictions) do
    valid?(manifest, recipient) and
      Enum.all?(manifest["contributors"], &allowed?(&1, project, recipient, restrictions))
  end

  @doc "Construct a new terminal document from only still-authorized attempted scope."
  def recovery(manifest, project, recipient, restrictions, purpose \\ "resolved") do
    attempts = List.wrap(manifest)

    if purpose in @terminal and attempts != [] and Enum.all?(attempts, &valid?(&1, recipient)) do
      # More than one attempted fact can owe the same receiver one closure.
      # Take the representative fact ID from a currently visible attempt.
      visible =
        for attempt <- attempts,
            source <- attempt["contributors"],
            allowed?(source, project, recipient, restrictions),
            do: {attempt, source}

      case visible do
        [] ->
          {:error, :no_current_grant}

        [{first, _} | _] ->
          sources = visible |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort_by(& &1["id"])

          freeze(%{
            first
            | "purpose" => purpose,
              "contributors" => sources,
              "impacts" => [],
              "flap_event" => nil,
              "urgency" => nil,
              "health" => if(purpose in ~w(measured_recovery flapping_recovery), do: "OK")
          })
      end
    else
      {:error, :unknown_provenance}
    end
  end

  defp allowed?(
         %{"id" => id, "selector" => selector},
         %{recipients: owners, mappings: mappings, blocks: blocks},
         recipient,
         restrictions
       )
       when is_map(restrictions) do
    scope = NotificationRestrictions.scope_key(id, selector)
    key = NotificationProject.block_selector(%{id: id, selector: selector})

    Map.has_key?(owners, recipient) and not MapSet.member?(blocks, key) and
      recipient not in Map.get(restrictions, "*", []) and
      recipient not in Map.get(restrictions, scope, []) and
      Enum.any?(
        mappings,
        &(&1["recipient"] == recipient and NotificationRoute.matches?(selector, &1["match"]))
      )
  end

  defp allowed?(_, _, _, _), do: false

  @doc "Exact bytes for the isolated JSON receiver."
  def body(payload), do: Jason.encode!(payload)

  @doc "Check persisted bytes or a decoded document before admission."
  def matches?(manifest, payload) when is_map(payload), do: matches?(manifest, body(payload))
  def matches?(%{"body_sha256" => digest}, bytes) when is_binary(bytes), do: digest == hash(bytes)
  def matches?(_, _), do: false

  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp freeze(source) do
    manifest = Map.put(source, "supporter_ids", Enum.map(source["contributors"], & &1["id"]))

    cond do
      length(manifest["contributors"]) > @max_sources ->
        {:error, :projection_too_large}

      not Enum.all?(manifest["contributors"], &known?/1) ->
        {:error, :unknown_provenance}

      true ->
        payload = render(manifest)
        bytes = body(payload)
        manifest = Map.put(manifest, "body_sha256", hash(bytes))

        if byte_size(bytes) <= @max_body and byte_size(body(manifest)) <= @max_manifest,
          do: {:ok, payload, manifest},
          else: {:error, :projection_too_large}
    end
  end

  defp known?(%{"id" => "output:" <> stream, "selector" => %{"kind" => "health"} = selector}) do
    map_size(selector) == length(@health) and stream != "" and
      Enum.all?(@health, &(is_binary(selector[&1]) and selector[&1] != ""))
  end

  defp known?(%{
         "id" => "runner:" <> id,
         "selector" => %{"kind" => "runner", "runner_id" => id} = scope
       }),
       do: map_size(scope) == 2 and id != ""

  defp known?(%{
         "id" => "coverage:" <> id,
         "selector" => %{"kind" => "coverage", "coverage_source_id" => id} = scope
       }),
       do: map_size(scope) == 2 and id != ""

  defp known?(_), do: false

  defp valid?(
         %{
           "version" => 1,
           "recipient" => recipient,
           "fact_id" => fact,
           "purpose" => purpose,
           "contributors" => [_ | _] = contributors,
           "supporter_ids" => ids,
           "health" => health,
           "impacts" => impacts,
           "urgency" => urgency,
           "flap_event" => event,
           "body_sha256" => _
         } = manifest,
         recipient
       ) do
    map_size(manifest) == 11 and is_binary(fact) and purpose in (@open ++ @terminal) and
      health in [nil, "WARN", "CRIT", "OK", "UNKNOWN"] and
      urgency in [nil, "unspecified", "immediate", "routine"] and
      event in [nil, "started", "active", "ended"] and is_list(impacts) and
      Enum.all?(impacts, &is_binary/1) and
      length(contributors) <= @max_sources and Enum.all?(contributors, &known?/1) and
      ids == Enum.map(contributors, & &1["id"]) and matches?(manifest, render(manifest))
  end

  defp valid?(_, _), do: false

  defp render(manifest) do
    selectors = Enum.map(manifest["contributors"], & &1["selector"])
    count = length(selectors)
    loss = hd(selectors)["kind"] != "health"

    label =
      case selectors do
        [%{"kind" => "health"} = s] -> s["check_key"] <> " / " <> s["output_key"]
        [%{"kind" => "runner"}] -> "Runner monitoring"
        [%{"kind" => "coverage"}] -> "Coverage monitoring"
        _ -> "Shared condition"
      end

    %{
      "kind" => manifest["purpose"],
      "fact_id" => manifest["fact_id"],
      "incident_type" => if(loss, do: "monitoring_loss", else: "health"),
      "health" => manifest["health"],
      "urgency" => manifest["urgency"],
      "flap_event" => manifest["flap_event"],
      "impacts" => Enum.map(manifest["impacts"], &%{"key" => &1}),
      "label" => String.slice(label, 0, 240),
      "summary" => if(count == 1, do: "1 contributor", else: "#{count} contributors"),
      "count" => count,
      "contributors" => selectors
    }
  end
end
