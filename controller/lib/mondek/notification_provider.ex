# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProvider do
  @moduledoc """
  Version 1 notification decision boundary. Only the encoded request
  may leave the controller. Reviews, permissions and reply bindings are private.
  """
  alias Mondek.NotificationProviderFacts

  @roles ~w(page_owner email_owner page_backup email_backup page_secondary email_secondary notify_owner notify_backup notify_secondary)
  @reasons ~w(redundancy_available uncertain urgent maintenance_expected replacement_progressing)
  @max_request 16_384
  @max_reply 1_024

  @doc false
  def validate_vocabulary!(roles, reasons) do
    require_valid(
      is_list(reasons) and reasons != [] and Enum.uniq(reasons) == reasons and
        Enum.all?(reasons, &(&1 in @reasons))
    )

    require_valid(
      Enum.all?(roles, fn {{_, _, urgency}, role} ->
        role in @roles and
          ((urgency == "immediate" and String.starts_with?(role, "page_")) or
             (urgency == "routine" and not String.starts_with?(role, "page_")))
      end)
    )
  end

  @doc "Describe the complete menu for independent provider and audience approval."
  def review(menu, profile) do
    {identity, _, _} = menu.key
    {generation, _, _, _} = identity
    NotificationProviderFacts.validate!(profile.context)
    reasons = profile.reasons

    require_valid(menu.decision_required and length(menu.alternatives) in 1..15)

    fallback = %{id: "fallback", sends: menu.fallback, omissions: []}
    options = [fallback | menu.alternatives]

    actions =
      for option <- options,
          send <- option.sends,
          uniq: true,
          do: {send.recipient, send.destination, send.urgency}

    roles = Map.take(profile.roles, actions)

    require_valid(
      map_size(roles) == length(actions) and
        length(Enum.uniq(Map.values(roles))) == length(actions)
    )

    validate_vocabulary!(roles, reasons)

    baseline = Map.new(menu.fallback, &{{&1.recipient, &1.destination}, &1.urgency})

    outcomes =
      for option <- options do
        sends =
          for s <- option.sends, do: Map.fetch!(roles, {s.recipient, s.destination, s.urgency})

        omissions =
          for o <- option.omissions do
            owner = o["recipient"]
            dest = o["destination"]
            urgency = Map.fetch!(baseline, {owner, dest})

            until =
              case o["disposition"] do
                "defer" -> o["seconds"]
                "replaced" -> :replaced
                "until_change" -> :material_change
              end

            %{action: Map.fetch!(roles, {owner, dest, urgency}), until: until}
          end

        %{send: Enum.sort(sends), omit: Enum.sort(omissions)}
      end

    # Distinct internal options must remain distinguishable on the wire.
    require_valid(Enum.uniq(outcomes) == outcomes)
    audiences = actions |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    require_valid(is_binary(profile.provider_id) and profile.provider_id != "")

    descriptor =
      {profile.provider_id, generation, menu.group_ids, roles, outcomes, reasons, profile.context}

    descriptor =
      if Map.has_key?(profile, :requirements),
        do:
          {descriptor, Enum.map(options, & &1.id), Map.take(profile.requirements, menu.group_ids)},
        else: descriptor

    stamp = :crypto.hash(:sha256, :erlang.term_to_binary(descriptor, [:deterministic]))
    %{permission: {:menu, stamp}, outcomes: outcomes, audiences: audiences, reasons: reasons}
  end

  @doc "Return encoded JSON and a separate local binding. Use the same absolute omission ends at disclosure and commit."
  def prepare(menu, profile, permissions, evidence, now, deadline, opts \\ []) do
    require_valid(DateTime.diff(deadline, now, :microsecond) in 1..5_000_000)
    eligible = Keyword.get(opts, :eligible, now)

    until_at = fn seconds ->
      at = DateTime.add(eligible, seconds)

      case opts[:ceiling] do
        nil -> at
        cap -> Enum.min([at, cap], DateTime)
      end
    end

    review = review(menu, profile)

    allowed =
      Enum.reduce(review.audiences, permissions.provider, fn id, acc ->
        MapSet.intersection(acc, Map.fetch!(permissions.audiences, id))
      end)

    require_valid(review.permission in allowed)

    deadline =
      Enum.reduce(review.outcomes, deadline, fn option, limit ->
        Enum.reduce(option.omit, limit, fn
          %{until: seconds}, limit when is_integer(seconds) ->
            Enum.min([limit, until_at.(seconds)], DateTime)

          _, limit ->
            limit
        end)
      end)

    require_valid(DateTime.before?(now, deadline))

    facts =
      NotificationProviderFacts.project!(
        menu,
        profile.context,
        allowed,
        evidence,
        deadline,
        Map.has_key?(profile, :requirements)
      )

    id = Ecto.UUID.generate()
    choices = ["fallback" | Enum.map(menu.alternatives, & &1.id)]

    {choices, offered} =
      eligible_options(profile, menu.group_ids, facts, Enum.zip(choices, review.outcomes))
      |> Enum.unzip()

    if length(choices) == 1 do
      {:fallback, :ineligible}
    else
      encode(id, menu.key, facts, deadline, review.reasons, choices, offered, until_at)
    end
  rescue
    _ in [ArgumentError, BadMapError, KeyError, FunctionClauseError, MatchError] ->
      {:fallback, :not_permitted}
  end

  defp encode(id, key, facts, deadline, reasons, choices, offered, until_at) do
    handles = Enum.map(choices, fn _ -> Ecto.UUID.generate() end)

    outcomes =
      Enum.zip_with(offered, handles, fn outcome, handle ->
        omit =
          Enum.map(outcome.omit, fn o ->
            until =
              case o.until do
                :material_change -> "material_change"
                :replaced -> "replaced"
                seconds -> until_at.(seconds) |> DateTime.to_iso8601()
              end

            %{action: o.action, until: until}
          end)

        %{handle: handle, send: outcome.send, omit: omit}
      end)

    body =
      Jason.encode!(%{
        version: 1,
        purpose: "notification",
        request_id: id,
        expires_at: DateTime.to_iso8601(deadline),
        facts: facts,
        fallback: hd(handles),
        outcomes: outcomes,
        reason_codes: reasons
      })

    require_valid(byte_size(body) <= @max_request)

    binding = %{
      id: id,
      key: key,
      deadline: deadline,
      choices:
        Map.new(Enum.zip(outcomes, choices), fn {o, choice} -> {o.handle, {choice, o.omit}} end),
      reasons: reasons
    }

    {:ok, body, binding}
  end

  @doc false
  def decode_unique!(bytes), do: Jason.decode!(bytes, objects: :ordered_objects) |> unique!()

  defp unique!(%Jason.OrderedObject{values: pairs}) do
    map = Map.new(pairs, fn {k, v} -> {k, unique!(v)} end)
    true = map_size(map) == length(pairs)
    map
  end

  defp unique!(list) when is_list(list), do: Enum.map(list, &unique!/1)
  defp unique!(value), do: value

  @doc "Only accept one exact, timely reply. Never include untrusted bytes in errors."
  def reply(binding, bytes, now) when is_binary(bytes) and byte_size(bytes) <= @max_reply do
    with :lt <- DateTime.compare(now, binding.deadline),
         {:ok, %Jason.OrderedObject{values: pairs}} when length(pairs) == 4 <-
           Jason.decode(bytes, objects: :ordered_objects),
         %{"version" => 1, "request_id" => id, "choice" => choice, "reason" => reason} <-
           Map.new(pairs),
         true <- id == binding.id and reason in binding.reasons,
         true <- choice == "abstain" or Map.has_key?(binding.choices, choice) do
      case choice do
        "abstain" ->
          {:fallback, :abstained}

        _ ->
          {id, omissions} = Map.fetch!(binding.choices, choice)
          {:ok, %{binding.key => id}, reason, omissions}
      end
    else
      _ -> {:fallback, :invalid_reply}
    end
  end

  def reply(_, _, _), do: {:fallback, :invalid_reply}

  @doc false
  def eligible_options(%{requirements: rules}, [group], facts, [fallback | alternatives]) do
    allowed =
      Enum.filter(alternatives, fn {id, _} ->
        conditions = get_in(rules, [group, id])

        is_map(conditions) and map_size(conditions) > 0 and
          Enum.all?(conditions, fn {k, v} -> Map.fetch(facts, k) == {:ok, v} end)
      end)

    [fallback | allowed]
  end

  def eligible_options(%{requirements: _}, _, _, [fallback | _]), do: [fallback]
  def eligible_options(_, _, _, options), do: options

  defp require_valid(true), do: :ok
  defp require_valid(false), do: raise(ArgumentError, "Unapproved notification projection")
end
