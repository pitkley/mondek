# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationUrgency do
  @moduledoc """
  Pure urgency preferences for one eligible fact at a time. No transport,
  authorization or scheduling decisions live here. An absent project is
  distinct from an explicitly unspecified preference within a project.
  """
  defstruct defaults: %{}, rules: %{}

  @health ~w(warn crit)
  @levels ~w(unspecified routine immediate)

  # Unmarked legacy definitions may have arbitrary fields with these names.
  # Keep the parameter schema and other outputs out of captured evidence.
  # The empty JSON path returns the whole decompressed definition. OFFSET 0
  # prevents PostgreSQL from inlining it into three separate field reads.
  defmacro declaration_pair(definition, key) do
    quote do
      fragment(
        "(SELECT ? FROM (SELECT ? #> '{}' AS doc OFFSET 0) AS cfg)",
        Mondek.NotificationUrgency.declaration_fields(fragment("cfg.doc"), unquote(key)),
        unquote(definition)
      )
    end
  end

  @doc false
  defmacro declaration_fields(doc, key) do
    quote do
      fragment(
        """
        CASE WHEN ?->'urgency_admitted' = 'true'::jsonb THEN
          ARRAY[
            coalesce(?->'urgency', '{}'::jsonb),
            coalesce((SELECT output->'urgency'
              FROM jsonb_array_elements(?->'outputs') AS output
              WHERE output->>'key' = ?), '{}'::jsonb)]
        END
        """,
        unquote(doc),
        unquote(doc),
        unquote(doc),
        unquote(key)
      )
    end
  end

  # Avoid constructing and decoding a JSON object for every generation in
  # the inventory. SQL NULL distinguishes legacy definitions from admitted
  # definitions with two empty preferences.
  def declarations(nil), do: %{}
  def declarations([check, output]), do: %{"check" => check, "output" => output}

  @doc "Validate version 1 and index the winning overrides, independent of sample inventory."
  def compile!(%{"version" => 1} = project) do
    keys!(project, ~w(version defaults overrides loss_overrides))
    defaults = Map.get(project, "defaults", %{})
    preferences!(defaults, ~w(warn crit loss), true)

    health = Map.get(project, "overrides", [])
    loss = Map.get(project, "loss_overrides", [])
    unless is_list(health) and is_list(loss), do: invalid!("Expected arrays of overrides")

    ids = Enum.map(health ++ loss, &rule_id!/1)
    if ids != Enum.uniq(ids), do: invalid!("Duplicate urgency rule ID")

    entries = Enum.flat_map(health, &health_entries!/1) ++ Enum.map(loss, &loss_entry!/1)

    # Check every exact selector against all broader matches, even for future inventory.
    groups = Enum.group_by(entries, &elem(&1, 0), &elem(&1, 1))

    rules =
      Map.new(groups, fn {{scope, field, qualifier} = key, candidates} ->
        general =
          case qualifier do
            nil ->
              []

            {output, _impact} ->
              Map.get(groups, {scope, field, output}, []) ++
                Map.get(groups, {scope, field, nil}, [])

            _ ->
              Map.get(groups, {scope, field, nil}, [])
          end

        {key, winner!(candidates ++ general, field)}
      end)

    %__MODULE__{defaults: defaults, rules: rules}
  end

  def compile!(_), do: invalid!("Expected urgency project version 1")

  @doc "Resolve both severities. Declaration arguments are for admitted values or simulation only."
  def health(project, fact, check \\ %{}, output \\ %{})
  def health(nil, _, _, _), do: :installation

  def health(%__MODULE__{} = project, fact, check, output) do
    preferences!(check, @health, false)
    preferences!(output, @health, false)
    # Inventory identities are already admitted. Match them verbatim: applying
    # manifest limits here could abort every report in the runner's upload.
    scope = {fact["source_id"], fact["check_key"]}
    key = fact["output_key"]
    impact = fact["impact_key"]

    Map.new(@health, fn field ->
      choice =
        project.rules[{scope, field, {key, impact}}] || override(project, scope, field, key) ||
          preference(output, field, "source_output") ||
          preference(check, field, "source_check") ||
          default(project, field)

      {field, choice}
    end)
  end

  def warnings(%{"warn" => %{urgency: "immediate"}, "crit" => %{urgency: crit}})
      when crit != "immediate",
      do: [
        "WARN is Immediate but CRIT is #{crit}. A failed WARN page may stop retrying on escalation."
      ]

  def warnings(_), do: []

  def loss(nil, _, _), do: :installation

  def loss(%__MODULE__{} = project, fact, recipient) do
    override(project, loss_scope!(fact), "loss", recipient) || default(project, "loss")
  end

  defp override(project, scope, field, key) do
    project.rules[{scope, field, key}] || project.rules[{scope, field, nil}]
  end

  defp default(project, field) do
    preference(project.defaults, field, "installation_default") ||
      %{urgency: "unspecified", origin: "unspecified"}
  end

  defp preference(values, field, origin) do
    if value = values[field], do: %{urgency: value, origin: origin}
  end

  @doc "Validate a project or scenario ID with the named destination alphabet."
  def id!(id) do
    unless is_binary(id) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, id),
      do: invalid!("Expected an ID of 1–64 letters, digits, underscores or hyphens")

    id
  end

  defp rule_id!(%{"id" => id, "priority" => priority})
       when is_binary(id) and is_integer(priority) and priority in -2_147_483_648..2_147_483_647 do
    id!(id)
  end

  defp rule_id!(_), do: invalid!("Each urgency rule needs an ID and integer priority")

  defp health_entries!(rule) do
    keys!(rule, ~w(id priority source_id check_key output_key impact_key warn crit))
    scope = {identity!(rule, "source_id"), identity!(rule, "check_key")}
    output = optional!(rule, "output_key")
    impact = optional!(rule, "impact_key")
    if impact && !output, do: invalid!("Impact override requires output_key")
    qualifier = if impact, do: {output, impact}, else: output
    values = Map.take(rule, @health)
    preferences!(values, @health, true)
    if values == %{}, do: invalid!("Health override needs warn or crit")
    for field <- Map.keys(values), do: {{scope, field, qualifier}, rule}
  end

  defp loss_entry!(rule) do
    keys!(rule, ~w(id priority runner_id coverage_source_id recipient loss))
    unless rule["loss"] in @levels, do: invalid!("Invalid loss urgency")
    recipient = if Map.has_key?(rule, "recipient"), do: id!(rule["recipient"])
    {{loss_scope!(rule), "loss", recipient}, rule}
  end

  # As in Protocol, exclude raw 16-byte values accepted by Ecto.UUID.cast/1.
  def runner_id!(value) do
    with <<_::binary-size(36)>> = id <- value,
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      uuid
    else
      _ -> invalid!("Expected runner_id to be a runner installation UUID")
    end
  end

  defp loss_scope!(rule) do
    case Map.keys(Map.take(rule, ~w(runner_id coverage_source_id))) do
      ["runner_id"] ->
        {:loss, "runner_id", runner_id!(rule["runner_id"])}

      ["coverage_source_id"] ->
        {:loss, "coverage_source_id", identity!(rule, "coverage_source_id")}

      _ ->
        invalid!("Loss requires exactly one runner_id or coverage_source_id")
    end
  end

  defp winner!(rules, field) do
    highest = Enum.max_by(rules, & &1["priority"])["priority"]

    case Enum.filter(rules, &(&1["priority"] == highest)) do
      [rule] ->
        %{
          urgency: rule[field],
          origin: "controller_override",
          rule_id: rule["id"],
          priority: highest
        }

      tied ->
        ids = tied |> Enum.map(& &1["id"]) |> Enum.sort() |> Enum.take(2) |> Enum.join(", ")
        invalid!("Tied winning #{field} overrides (#{ids})")
    end
  end

  defp preferences!(values, fields, allow_clear) do
    keys!(values, fields)

    for {field, value} <- values do
      unless value in @levels and (allow_clear or value != "unspecified"),
        do: invalid!("Invalid #{field} urgency")
    end
  end

  defp optional!(row, key), do: if(Map.has_key?(row, key), do: identity!(row, key))

  defp identity!(row, key) do
    value = row[key]

    unless is_binary(value) and byte_size(value) in 1..512 and String.trim(value) != "",
      do: invalid!("Expected a nonempty #{key}")

    value
  end

  defp keys!(row, allowed) do
    unless is_map(row) and Map.keys(row) -- allowed == [],
      do: invalid!("Expected an object with only #{Enum.join(allowed, ", ")}")
  end

  defp invalid!(message), do: raise(ArgumentError, message)
end
