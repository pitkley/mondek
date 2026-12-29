# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDelivery do
  @moduledoc "Immutable notification addressing and bounded, credential-safe transport."

  @mailbox ~r/\A[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\z/

  def enabled?, do: Application.get_env(:mondek, :notification_adapter, :webhook) != :off

  def channel("mailto:" <> _), do: "smtp"
  def channel("webhook:" <> _), do: "webhook_http"
  def channel(_), do: "webhook"

  def validate_config!(options) do
    valid_host? =
      is_binary(options[:host]) && byte_size(options[:host]) in 1..253 &&
        Regex.match?(~r/\A[a-zA-Z0-9.:-]+\z/, options[:host])

    username = options[:username]
    password = options[:password]
    credentials? = is_binary(username) && username != "" && is_binary(password) && password != ""
    anonymous? = is_nil(username) && is_nil(password)

    unless valid_host? && valid_mailbox?(options[:from]) && valid_mailbox?(options[:to]) &&
             options[:port] in 1..65_535 && options[:transport] in [:plain, :starttls, :tls] &&
             options[:timeout_ms] in 1000..30_000 && (anonymous? || credentials?) &&
             (anonymous? || options[:transport] != :plain) do
      raise ArgumentError,
            "Invalid SMTP configuration: require host, one bare sender/recipient address, valid port/timeout, and paired credentials with TLS"
    end

    options
  end

  def snapshot(payload, label, summary, measured_health, original \\ nil) do
    summary =
      case payload["flapping"] do
        nil ->
          summary

        flap ->
          failures =
            case flap["failure_episodes"] do
              1 -> "1 failure"
              64 -> "At least 64 failures"
              count -> "#{count} failures"
            end

          suppressed =
            if flap["suppressed_count"] == 1,
              do: "1 notification",
              else: "#{flap["suppressed_count"]} notifications"

          "Flapping #{flap["event"]}. Current health #{flap["health"]}. #{failures} in the last hour. #{suppressed} suppressed since #{flap["since"]}. #{summary}"
      end

    target = original || active_target()

    cond do
      target.payload["webhook_delivery"] ->
        Mondek.WebhookNotification.snapshot_for(
          payload,
          label,
          summary,
          measured_health,
          target.payload["webhook_delivery"]
        )

      target.payload["email"] ->
        email(
          payload,
          label,
          summary,
          measured_health,
          target.destination,
          target.payload["email"]
        )

      true ->
        {payload, target.destination}
    end
  end

  # Freeze only the same non-secret routing metadata used by occurrences.
  # A deferred stability event cannot render a body until health qualifies.
  def active_targets do
    case Application.get_env(:mondek, :notification_destinations) do
      %{active_ids: ids} = file -> Enum.map(ids, &target(file, &1))
      _ -> [legacy_target()]
    end
  end

  def active_target, do: hd(active_targets())

  @doc false
  def named_target(id),
    do: target(Application.fetch_env!(:mondek, :notification_destinations), id)

  defp target(file, id) do
    case Map.fetch!(file.destinations, id) do
      %{type: :smtp, to: mailbox} ->
        email_target(Map.fetch!(file.smtp, mailbox))

      %{type: :webhook} ->
        address = Mondek.WebhookNotification.address(file.webhook, id)
        %{destination: "webhook:" <> id, payload: %{"webhook_delivery" => address}}
    end
  end

  defp email_target(options) do
    address = %{
      "from" => options[:from],
      "public_url" => Application.get_env(:mondek, :public_url) || MondekWeb.Endpoint.url()
    }

    destination = "mailto:" <> options[:to]
    %{destination: destination, payload: %{"email" => bind_email(destination, address)}}
  end

  defp legacy_target do
    cond do
      Application.get_env(:mondek, :notification_adapter, :webhook) == :smtp ->
        email_target(Application.fetch_env!(:mondek, :smtp))

      Application.get_env(:mondek, :webhook) ->
        address = Mondek.WebhookNotification.active_address()

        %{
          destination: "webhook:" <> address["destination_id"],
          payload: %{"webhook_delivery" => address}
        }

      true ->
        %{destination: Application.fetch_env!(:mondek, :webhook_url), payload: %{}}
    end
  end

  # A legacy attempt can acquire a new closure or batch after the mailbox
  # is adopted. Bind that new work without rewriting the original message.
  @doc false
  def bind_email("mailto:" <> recipient, address) do
    case Application.get_env(:mondek, :notification_destinations) do
      %{smtp: %{^recipient => options}} ->
        Map.put_new(address, "destination_id", Keyword.fetch!(options, :destination_id))

      _ ->
        address
    end
  end

  defp email(payload, label, summary, measured_health, destination, address) do
    address = bind_email(destination, address)

    metadata =
      Map.merge(Map.take(address, ~w(from public_url destination_id)), %{
        "label" => label,
        "summary" => summary,
        "measured_health" => measured_health
      })

    payload = Map.put(payload, "email", metadata)
    {:ok, inserted_at, _} = DateTime.from_iso8601(payload["created_at"])

    # Persist the rendered message as well as its provenance. A later code
    # upgrade must not rewrite an already attempted notification on retry.
    frozen =
      message(%{
        payload: payload,
        id: payload["occurrence_id"],
        destination: destination,
        inserted_at: inserted_at
      })

    {put_in(payload, ["email", "message"], frozen), destination}
  end

  def transport_deadline(at),
    do: DateTime.add(at, Application.fetch_env!(:mondek, :transport_hold_seconds))

  def expired?(%{transport_expires_at: nil}, _at), do: false
  def expired?(notice, at), do: DateTime.compare(at, notice.transport_expires_at) != :lt

  def available?(notice), do: route(notice) != :unavailable

  @doc false
  def route(%{destination: "webhook:" <> id} = notice) do
    if get_in(notice.payload, ["webhook_delivery", "destination_id"]) == id and
         Mondek.WebhookNotification.available?(notice) do
      case Application.get_env(:mondek, :notification_destinations) do
        nil -> :legacy
        %{destinations: %{^id => %{type: :webhook}}} -> {:destination, id}
        _ -> :unavailable
      end
    else
      :unavailable
    end
  end

  def route(%{destination: "mailto:" <> recipient} = notice) do
    case smtp_transport(recipient, notice.payload["email"] || %{}) do
      nil -> :unavailable
      options -> if id = options[:destination_id], do: {:destination, id}, else: :legacy
    end
  end

  # Local development HTTP jobs have no file destination identity.
  def route(_) do
    if is_nil(Application.get_env(:mondek, :notification_destinations)),
      do: :legacy,
      else: :unavailable
  end

  defp smtp_transport(recipient, metadata) do
    if valid_mailbox?(recipient) and valid_mailbox?(metadata["from"]) do
      frozen = metadata["destination_id"]

      case Application.get_env(:mondek, :notification_destinations) do
        nil when is_nil(frozen) ->
          Application.get_env(:mondek, :smtp)

        %{smtp: %{^recipient => options}} ->
          id = Keyword.fetch!(options, :destination_id)
          if is_nil(frozen) or frozen == id, do: options

        _ ->
          nil
      end
    end
  end

  @max_projection 262_144

  @doc "Render from admitted bytes, using only the frozen transport metadata."
  def render_projection(%{projection: %{"manifest" => manifest}} = row, bytes)
      when is_binary(bytes) do
    if Mondek.NotificationProjection.matches?(manifest, bytes),
      do: encode_projection(row, bytes),
      else: {:error, :unsafe_projection}
  end

  # Measure the complete one-member summary before checkout. Never return
  # its bytes or admit a singleton through the group delivery API.
  @doc false
  def oversized_singleton?(row, bytes, limit) do
    with {:ok, %{"count" => 1} = doc} <- Jason.decode(bytes),
         true <- valid_burst?(doc, row.id, 1) do
      singleton_overflow?(row, bytes, limit)
    else
      _ -> false
    end
  end

  defp singleton_overflow?(row, bytes, limit) do
    byte_size(bytes) > limit or
      case encode_projection(row, bytes) do
        {:error, :projection_too_large} ->
          true

        {:ok, encoded} ->
          body =
            get_in(encoded.payload, ["email", "message"]) ||
              get_in(encoded.payload, ["webhook_delivery", "body"])

          byte_size(body) > limit

        _ ->
          false
      end
  end

  @doc "The group admission checks each member and binds the complete envelope digest."
  def render_group(row, bytes) when is_binary(bytes) do
    with true <- byte_size(bytes) <= @max_projection,
         {:ok, %{"kind" => kind, "members" => members, "count" => count} = doc} <-
           Jason.decode(bytes),
         true <-
           valid_burst?(doc, row.id, 2) or
             (kind in ~w(exact_case interruptions) and is_list(members) and
                ((count in 2..100 and length(members) == count) or
                   (kind == "interruptions" and is_integer(count) and count > 0 and
                      length(members) == min(count, 20) and doc["path"] == "/notifications"))) do
      encode_projection(row, bytes)
    else
      _ -> {:error, :unsafe_projection}
    end
  end

  defp valid_burst?(
         %{
           "version" => 1,
           "id" => id,
           "kind" => "routine_burst",
           "members" => members,
           "count" => n,
           "direction" => direction
         },
         id,
         minimum
       )
       when is_integer(n) and n >= minimum and n <= 100 and length(members) == n and
              direction in ~w(failure measured_recovery withdrawal closure) do
    Enum.all?(members, fn
      %{
        "contributors" => [
          %{
            "kind" => "health",
            "check_key" => k,
            "output_key" => o,
            "runner_id" => r,
            "source_id" => s
          }
        ],
        "kind" => kind
      } = item
      when is_binary(k) and is_binary(o) and is_binary(r) and is_binary(s) ->
        if direction == "failure",
          do: kind in ~w(firing update) and item["health"] in ~w(WARN CRIT),
          else: kind == direction

      _ ->
        false
    end)
  end

  defp valid_burst?(_, _, _), do: false

  def deliver_projection(row, bytes) do
    with {:ok, encoded} <- render_projection(row, bytes), do: deliver_named(encoded)
  end

  def deliver_group(row, bytes) do
    with {:ok, encoded} <- render_group(row, bytes), do: deliver_named(encoded)
  end

  @doc false
  def deliver_routing_summary(target, id, at, count) when is_integer(count) and count > 0 do
    body = %{"kind" => "routing_issues", "count" => count, "path" => "/notifications"}
    row = Map.merge(target, %{id: id, inserted_at: at})
    with {:ok, encoded} <- encode_projection(row, Jason.encode!(body)), do: deliver_named(encoded)
  end

  @doc false
  def deliver_named(row) do
    case route(row) do
      {:destination, _} -> deliver(row)
      _ -> {:error, :configuration_unavailable}
    end
  end

  defp encode_projection(_, bytes) when byte_size(bytes) > @max_projection,
    do: {:error, :projection_too_large}

  defp encode_projection(%{destination: "webhook:" <> _} = row, bytes) do
    address = row.payload["webhook_delivery"]

    rendered =
      case address["template"] do
        nil ->
          bytes

        template ->
          doc = document(row, address, bytes)

          if doc["notification"]["event"] == "routine_burst" do
            if String.length(doc["notification"]["summary"]) > 4000,
              do: :overflow,
              else: Mondek.NotificationTemplate.render_bounded!(template, doc)
          else
            Mondek.NotificationTemplate.render!(template, doc)
          end
      end

    limit =
      if address["template"] && Jason.decode!(bytes)["kind"] == "routine_burst",
        do: 24000,
        else: @max_projection

    if is_binary(rendered) and byte_size(rendered) <= limit,
      do: {:ok, put_in(row.payload["webhook_delivery"]["body"], rendered)},
      else: {:error, :projection_too_large}
  rescue
    ArgumentError -> {:error, :webhook_template_failed}
  end

  defp encode_projection(%{destination: "mailto:" <> recipient} = row, bytes) do
    address = row.payload["email"]
    doc = document(row, address, bytes)
    notification = doc["notification"]
    subject = String.slice("[Mondek] " <> notification["title"], 0, 180)

    text =
      Enum.join(
        [
          notification["title"],
          doc["evidence"]["scope"],
          notification["summary"],
          "Open Mondek: " <> doc["incident"]["url"],
          "Notification created: " <> notification["created_at"]
        ],
        "\n\n"
      )

    message = mime(row, address, recipient, subject, text)

    if byte_size(message) <= @max_projection,
      do: {:ok, put_in(row.payload["email"]["message"], message)},
      else: {:error, :projection_too_large}
  end

  defp encode_projection(_, _), do: {:error, :unsafe_projection}

  defp document(row, address, bytes) do
    Mondek.RoutedNotificationDocument.build(
      Jason.decode!(bytes),
      row.id,
      row.inserted_at,
      address["public_url"]
    )
  end

  def deliver(%{destination: "mailto:" <> recipient} = occurrence) do
    metadata = occurrence.payload["email"] || %{}

    if options = smtp_transport(recipient, metadata) do
      email = {metadata["from"], [recipient], message(occurrence)}

      # Disable the library's own retries: every network attempt must have its
      # own committed database record. Linking also stops I/O if its owner dies.
      task =
        Task.async(fn ->
          # Bound hostile multi-line replies as well as elapsed time. A killed
          # task also terminates its linked Oban execution, leaving the committed
          # attempt ambiguous and recoverable, without logging process contents.
          Process.flag(:max_heap_size, %{
            size: 2_000_000,
            kill: true,
            error_logger: false,
            include_shared_binaries: true
          })

          try do
            case :gen_smtp_client.send_blocking(email, smtp_options(options)) do
              receipt when is_binary(receipt) -> {:ok, :smtp}
              result -> {:error, smtp_error(result)}
            end
          catch
            _, _ -> {:error, :smtp_rejected_or_unavailable}
          end
        end)

      case Task.yield(task, options[:timeout_ms]) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _ -> {:error, :smtp_timeout_or_ambiguous}
      end
    else
      {:error, :smtp_configuration_unavailable}
    end
  end

  def deliver(%{destination: "webhook:" <> _} = occurrence) do
    if available?(occurrence),
      do: Mondek.WebhookNotification.deliver(occurrence),
      else: {:error, :webhook_configuration_unavailable}
  end

  def deliver(occurrence) do
    if available?(occurrence),
      do: deliver_local(occurrence),
      else: {:error, :webhook_configuration_unavailable}
  end

  defp deliver_local(occurrence) do
    uri = URI.parse(occurrence.destination)

    if uri.scheme == "http" and uri.host in ["target", "127.0.0.1", "localhost", "::1"] and
         is_nil(uri.userinfo) do
      :httpc.request(
        :post,
        {String.to_charlist(occurrence.destination),
         [{~c"x-mondek-occurrence", String.to_charlist(occurrence.id)}], ~c"application/json",
         Jason.encode!(occurrence.payload)},
        [timeout: 3000, connect_timeout: 1000, autoredirect: false],
        body_format: :binary
      )
    else
      {:error, :nonlocal_destination}
    end
  end

  @doc "The same occurrence always renders the same message, including its Message-ID."
  def message(%{payload: %{"email" => %{"message" => frozen}}}) when is_binary(frozen), do: frozen

  def message(occurrence) do
    payload = occurrence.payload
    metadata = payload["email"]
    recipient = String.replace_prefix(occurrence.destination, "mailto:", "")

    health =
      get_in(payload, ["flapping", "health"]) || payload["health"] ||
        payload["group_health_at_creation"] || "UNKNOWN"

    heading = heading(payload)
    label = metadata["label"] || payload["result_key"] || "Monitoring condition"

    subject_health =
      case heading do
        "MONITORING LOST" -> ""
        "MONITORING RESTORED" -> ""
        "RECOVERED" -> " #{metadata["measured_health"] || "OK"}"
        "CLOSED" -> ""
        _ -> " #{health}"
      end

    subject = "[Mondek] #{heading}#{subject_health}: #{label}" |> String.slice(0, 180)

    incident_id =
      payload["correlation_case_id"] || payload["monitoring_incident_id"] ||
        payload["condition_incident_id"] ||
        payload["incident_id"]

    incident_path =
      if payload["correlation_case_id"],
        do: "/incidents/cases/",
        else:
          if(payload["incident_type"] == "monitoring_loss",
            do: "/incidents/loss/",
            else: "/incidents/health/"
          )

    url =
      String.trim_trailing(metadata["public_url"], "/") <>
        incident_path <> incident_id <> if(payload["correlation_case_id"], do: "", else: "/full")

    target = payload["target"] || %{}

    body =
      [
        "#{heading}: #{label}",
        severity_line(payload, health),
        if(heading == "RECOVERED",
          do: "Recovery measurement: #{metadata["measured_health"] || "OK"}"
        ),
        if(payload["incident_type"] != "monitoring_loss",
          do:
            "Environment: #{payload["environment_label"] || payload["environment"] || "Unspecified"}"
        ),
        if(map_size(target) > 0, do: "Target: #{target["label"] || target["key"]}"),
        if(payload["correlation_case_id"],
          do: "#{payload["scope"]}\n#{Jason.encode!(payload["members"])}"
        ),
        monitoring_scope(payload),
        monitoring_restoration(payload),
        metadata["summary"] && "\n#{metadata["summary"]}",
        closure(payload),
        "\nOpen incident: #{url}",
        "\nNotification created: #{payload["created_at"]}",
        if(payload["incident_type"] != "monitoring_loss",
          do: "Measurement source time: #{payload["source_at"] || "Unavailable"}"
        ),
        "Notification ID: #{occurrence.id}",
        if(payload["incident_type"] == "monitoring_loss",
          do:
            "\nThis is a snapshot. Open the incident for current monitoring coverage and affected results. Target health remains separate.",
          else:
            "\nThis is a snapshot. Open the incident for current health and contributing checks."
        ),
        "Retries preserve this notification ID; duplicate delivery is possible."
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")
      |> String.slice(0, 24_000)

    mime(occurrence, metadata, recipient, subject, body)
  end

  defp mime(occurrence, metadata, recipient, subject, body) do
    [
      "From: #{metadata["from"]}",
      "To: #{recipient}",
      "Date: #{mail_date(occurrence.inserted_at)}",
      "Subject: #{encoded_subject(subject)}",
      "Message-ID: <#{occurrence.id}@mondek.invalid>",
      "X-Mondek-Occurrence: #{occurrence.id}",
      "MIME-Version: 1.0",
      "Content-Type: text/plain; charset=UTF-8",
      "Content-Transfer-Encoding: base64",
      "",
      body
      |> Base.encode64()
      |> String.codepoints()
      |> Enum.chunk_every(76)
      |> Enum.map_join("\r\n", &Enum.join/1),
      ""
    ]
    |> Enum.join("\r\n")
  end

  defp valid_mailbox?(value),
    do: is_binary(value) && byte_size(value) in 3..254 && Regex.match?(@mailbox, value)

  # Never return peer-supplied response text: relays may echo AUTH material or
  # other secrets. These atoms are safe to persist in both attempts and Oban.
  defp smtp_error({:error, _, {:permanent_failure, _, :auth_failed}}),
    do: :smtp_authentication_rejected

  defp smtp_error({:error, _, {:missing_requirement, _, :auth}}),
    do: :smtp_authentication_unavailable

  defp smtp_error({:error, _, {:missing_requirement, _, :tls}}),
    do: :smtp_tls_required

  defp smtp_error({:error, _, {:temporary_failure, _, :tls_failed}}), do: :smtp_tls_rejected

  defp smtp_error({:error, _, {:network_failure, _, {:error, {:tls_alert, _}}}}),
    do: :smtp_tls_rejected

  defp smtp_error({:error, _, {:network_failure, _, {:error, :econnrefused}}}),
    do: :smtp_connection_refused

  defp smtp_error(_), do: :smtp_rejected_or_unavailable

  defp severity_line(%{"incident_type" => "monitoring_loss", "kind" => "resolved"}, _health),
    do: "This monitoring episode ended. Target-health incidents remain independent."

  defp severity_line(%{"incident_type" => "monitoring_loss"}, _health),
    do: "Monitoring visibility is affected; this is not a measured target-health failure."

  defp severity_line(%{"flapping" => _}, health), do: "Current qualified health: #{health}"
  defp severity_line(%{"kind" => "resolved"}, health), do: "Previous incident severity: #{health}"
  defp severity_line(_, health), do: "Incident severity at notification creation: #{health}"

  defp monitoring_scope(%{"incident_type" => "monitoring_loss"} = payload) do
    members = Enum.take(payload["member_snapshot"] || [], 20)

    rows =
      Enum.map_join(members, "\n", fn member ->
        target = member["target"] || %{}

        "- #{member["label"] || member["key"]}: #{monitoring_reason(member["knowledge"])} · #{target["label"] || target["key"] || "Target not declared"} · #{member["environment"] || "Environment not declared"}"
      end)

    count = payload["member_count"] || length(members)

    excerpt =
      if count > length(members),
        do:
          "\nShowing #{length(members)} of #{count} affected results. Open the incident for current membership.",
        else: ""

    "Affected results in this notification: #{count}\n" <> rows <> excerpt
  end

  defp monitoring_scope(_), do: nil

  defp monitoring_restoration(
         %{"incident_type" => "monitoring_loss", "closure_reason" => "monitoring_restored"} =
           payload
       ) do
    times =
      (payload["closing_evidence"] || [])
      |> Enum.map(& &1["source_at"])
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.take(3)

    if times != [],
      do:
        "Restoration measurement source times (sample): #{Enum.join(times, ", ")}. Open the incident for retained evidence."
  end

  defp monitoring_restoration(_), do: nil

  defp monitoring_reason("control_contact_overdue"), do: "Control contact overdue"
  defp monitoring_reason("awaiting_new_measurement"), do: "Awaiting a new measurement"
  defp monitoring_reason("awaiting_coverage_measurement"), do: "Awaiting coverage measurement"
  defp monitoring_reason("no_selected_runner"), do: "No selected runner"
  defp monitoring_reason("stale"), do: "Overdue"
  defp monitoring_reason("awaiting"), do: "Awaiting measurement"
  defp monitoring_reason("unavailable"), do: "Unavailable"
  defp monitoring_reason(_), do: "Measurement unavailable"

  def heading(%{"flapping" => %{"event" => "started"}}), do: "FLAPPING DETECTED"
  def heading(%{"flapping" => %{"event" => "ended"}}), do: "FLAPPING ENDED"

  def heading(%{
        "incident_type" => "monitoring_loss",
        "kind" => "resolved",
        "closure_reason" => "monitoring_restored"
      }),
      do: "MONITORING RESTORED"

  def heading(%{"incident_type" => "monitoring_loss", "kind" => "resolved"}), do: "CLOSED"
  def heading(%{"incident_type" => "monitoring_loss"}), do: "MONITORING LOST"
  def heading(%{"kind" => "flapping_recovery"}), do: "RECOVERED"
  def heading(%{"kind" => "resolved", "closure_reason" => "measured_recovery"}), do: "RECOVERED"
  def heading(%{"kind" => "resolved"}), do: "CLOSED"
  def heading(%{"kind" => "update"}), do: "UPDATED"
  def heading(%{"requested_fact" => %{"kind" => "impact"}}), do: "UPDATED"
  def heading(_), do: "PROBLEM"

  defp closure(%{
         "incident_type" => "monitoring_loss",
         "kind" => "resolved",
         "closure_reason" => "monitoring_restored"
       }),
       do:
         "\nClosure: Fresh measurements restored monitoring. This does not establish healthy targets."

  defp closure(%{"incident_type" => "monitoring_loss", "kind" => "resolved"}),
    do:
      "\nClosure: Monitoring scope withdrawn. This administrative closure does not establish restored monitoring or target recovery."

  defp closure(%{"kind" => "flapping_recovery"}),
    do: "\nThe result measured OK. The incident remains open while flapping."

  defp closure(%{"kind" => "resolved", "closure_reason" => "measured_recovery"}),
    do: "\nClosure: Measured recovery."

  defp closure(%{"kind" => "resolved", "closure_reason" => "configuration_changed"}),
    do:
      "\nClosure: Configuration changed. This does not establish recovery under the previous settings."

  defp closure(%{"kind" => "resolved"} = payload),
    do:
      "\nClosure: #{String.replace(payload["closure_reason"] || "see incident history", "_", " ")}. Recovery was not established for all contributing checks."

  defp closure(_), do: nil

  defp mail_date(at), do: Calendar.strftime(at, "%a, %d %b %Y %H:%M:%S +0000")

  defp encoded_subject(value) do
    {chunks, last} =
      Enum.reduce(String.codepoints(value), {[], ""}, fn point, {chunks, current} ->
        if byte_size(current <> point) > 42,
          do: {[current | chunks], point},
          else: {chunks, current <> point}
      end)

    [last | chunks]
    |> Enum.reverse()
    |> Enum.map_join("\r\n ", &("=?UTF-8?B?" <> Base.encode64(&1) <> "?="))
  end

  defp smtp_options(options) do
    tls_options = [
      verify: :verify_peer,
      packet_size: 8192,
      cacerts: :public_key.cacerts_get(),
      depth: 10,
      server_name_indication: String.to_charlist(options[:host]),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)],
      versions: [:"tlsv1.2", :"tlsv1.3"]
    ]

    [
      relay: String.to_charlist(options[:host]),
      port: options[:port],
      hostname: ~c"mondek",
      no_mx_lookups: true,
      retries: 0,
      timeout: min(options[:timeout_ms], 5000),
      tls: if(options[:transport] == :starttls, do: :always, else: :never),
      ssl: options[:transport] == :tls,
      tls_options: tls_options,
      sockopts: [packet_size: 8192] ++ if(options[:transport] == :tls, do: tls_options, else: []),
      auth: if(options[:username], do: :always, else: :never)
    ] ++
      if(options[:username],
        do: [username: options[:username], password: options[:password]],
        else: []
      )
  end
end
