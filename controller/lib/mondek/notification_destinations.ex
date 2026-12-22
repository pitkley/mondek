# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDestinations do
  @moduledoc """
  Private startup configuration. The active selection controls new work.
  Inactive definitions remain available to their own frozen deliveries.
  """
  alias Mondek.{NotificationDelivery, WebhookNotification}

  @legacy ~w(MONDEK_WEBHOOK_CONFIG_FILE MONDEK_WEBHOOK_CONFIG_GROUP_ID MONDEK_WEBHOOK_URL
             MONDEK_SMTP_HOST MONDEK_SMTP_PORT MONDEK_SMTP_TRANSPORT MONDEK_SMTP_USERNAME
             MONDEK_SMTP_PASSWORD MONDEK_SMTP_FROM MONDEK_SMTP_TO MONDEK_SMTP_TIMEOUT_MS)

  def runtime!(settings) do
    if settings["MONDEK_NOTIFICATION_ADAPTER"] not in [nil, "", "file", "off"] or
         Enum.any?(@legacy, &(settings[&1] not in [nil, ""])) do
      raise ArgumentError,
            "MONDEK_NOTIFICATION_CONFIG_FILE requires removing legacy transport settings and unsetting MONDEK_NOTIFICATION_ADAPTER or setting it to file or off"
    end

    group =
      case settings["MONDEK_NOTIFICATION_CONFIG_GROUP_ID"] do
        blank when blank in [nil, ""] ->
          nil

        value ->
          case Integer.parse(value) do
            {id, ""} when id in 0..4_294_967_294 ->
              id

            _ ->
              raise ArgumentError,
                    "MONDEK_NOTIFICATION_CONFIG_GROUP_ID must be an integer from 0 to 4294967294"
          end
      end

    load!(settings["MONDEK_NOTIFICATION_CONFIG_FILE"], group)
  rescue
    error in ArgumentError ->
      if settings["MONDEK_NOTIFICATION_ADAPTER"] == "off" do
        IO.warn("Notification delivery paused. " <> Exception.message(error), [])
        :invalid
      else
        reraise error, __STACKTRACE__
      end
  end

  def load!(path, group_id \\ nil), do: load!(path, group_id, :production)

  # Runtime configuration never opts into multi-destination qualification.
  @doc false
  def load!(path, group_id, mode) do
    raw =
      path
      |> WebhookNotification.read_private_file!(group_id)
      |> Jason.decode!(objects: :ordered_objects)
      |> unique_fields!()

    %{"revision" => revision, "active" => selected, "destinations" => entries} = raw
    true = is_list(selected) and length(selected) in 1..16
    true = mode == :qualification or length(selected) == 1
    [active | _] = ids = Enum.sort(selected)
    true = ids == Enum.uniq(ids)
    true = map_size(raw) == 3 and revision in 1..9_223_372_036_854_775_807
    true = is_list(entries) and length(entries) in 1..16
    parsed = Enum.map(entries, &destination!(&1, path))
    destinations = Map.new(parsed, fn {id, definition, _} -> {id, definition} end)

    true =
      map_size(destinations) == length(entries) and
        Enum.all?(ids, &Map.has_key?(destinations, &1))

    mail = for {_, %{type: :smtp, to: to}, options} <- parsed, do: {to, options}
    hooks = for {id, %{type: :webhook}, options} <- parsed, into: %{}, do: {id, options}
    true = length(mail) == map_size(Map.new(mail))
    true = map_size(hooks) == length(Enum.uniq_by(hooks, fn {_, hook} -> endpoint(hook.url) end))

    webhook =
      if map_size(hooks) > 0,
        do: %{active: if(Map.has_key?(hooks, active), do: active), destinations: hooks}

    %{
      revision: revision,
      active: active,
      active_ids: ids,
      destinations: destinations,
      smtp: Map.new(mail),
      webhook: webhook
    }
  rescue
    _ ->
      raise ArgumentError,
            "Invalid notification configuration. Check private file permissions, revision, exactly one active ID, unique IDs and endpoints, and transport settings"
  end

  # Reject duplicate JSON properties before decoding into maps loses the
  # distinction between two different revisions, selections or addresses.
  defp unique_fields!(%Jason.OrderedObject{values: pairs}) do
    object = Map.new(pairs, fn {key, value} -> {key, unique_fields!(value)} end)
    true = map_size(object) == length(pairs)
    object
  end

  defp unique_fields!(list) when is_list(list), do: Enum.map(list, &unique_fields!/1)
  defp unique_fields!(value), do: value

  defp destination!(%{"id" => id, "label" => label, "type" => type} = entry, path) do
    true = Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, id)

    true =
      String.trim(label) != "" and String.length(label) <= 128 and
        not Regex.match?(~r/[\x00-\x1f\x7f]/, label)

    fields = Map.drop(entry, ~w(id label type))

    case type do
      "smtp" ->
        options = smtp!(id, fields)
        {id, %{type: :smtp, label: label, to: options[:to]}, options}

      "webhook" ->
        options = WebhookNotification.destination_options!(id, fields, path)
        {id, %{type: :webhook, label: label, url: options.url}, options}
    end
  end

  # Compare equivalent authorities for alias detection only. Frozen ownership
  # continues to use the exact URL fingerprint, including path and query.
  defp endpoint(url) do
    uri = URI.new!(url)
    {uri.scheme, String.downcase(uri.host), uri.port, uri.path || "/", uri.query}
  end

  defp smtp!(id, fields) do
    true = Map.drop(fields, ~w(host port transport username password from to timeout_ms)) == %{}

    transport =
      Map.fetch!(
        %{"plain" => :plain, "starttls" => :starttls, "tls" => :tls},
        Map.get(fields, "transport", "plain")
      )

    NotificationDelivery.validate_config!(
      destination_id: id,
      host: fields["host"],
      port: Map.get(fields, "port", 25),
      transport: transport,
      username: fields["username"],
      password: fields["password"],
      from: fields["from"],
      to: fields["to"],
      timeout_ms: Map.get(fields, "timeout_ms", 10_000)
    )
  end
end
