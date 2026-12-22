# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationTests do
  @moduledoc """
  One-shot synthetic probes for named receivers. Only the admitted test ID
  and sanitized metadata survive. An interrupted attempt is never replayed.
  """
  use Ecto.Schema
  import Ecto.Query

  alias Mondek.{
    Monitoring,
    NotificationActivation,
    NotificationDelivery,
    NotificationDestinations,
    Repo,
    WebhookNotification
  }

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "notification_tests" do
    field :destination_id, :string
    field :generation, :integer
    field :actor, :string
    field :status, :string
    field :inserted_at, :utc_datetime_usec
  end

  def panel do
    case Application.get_env(:mondek, :notification_destinations) do
      nil ->
        nil

      :invalid ->
        %{revision: nil, destinations: [], history: history()}

      config ->
        destinations =
          for id <- Enum.sort(Map.keys(config.destinations)) do
            d = config.destinations[id]

            %{
              id: id,
              label: d.label,
              transport: if(d.type == :smtp, do: "Email", else: "Webhook"),
              active: id in config.active_ids
            }
          end

        %{revision: config.revision, destinations: destinations, history: history()}
    end
  end

  def validate_file do
    file = NotificationDestinations.runtime!(System.get_env())

    with {:ok, revision} <- NotificationActivation.preview(file) do
      {:ok, revision, file == Application.get_env(:mondek, :notification_destinations)}
    end
  rescue
    _ in ArgumentError -> {:error, :invalid}
  end

  def history do
    Repo.all(from t in __MODULE__, order_by: [desc: t.inserted_at], limit: 10)
  end

  def send_test(id, actor) when is_binary(id) and is_binary(actor) do
    with {:ok, test} <- admit(id, actor) do
      status = deliver(test)
      test |> Ecto.Changeset.change(status: status) |> Repo.update!()
      {:ok, status}
    end
  end

  defp admit(id, actor) do
    Repo.transaction(fn ->
      NotificationActivation.lock!()
      unless NotificationDelivery.enabled?(), do: Repo.rollback(:paused)
      config = Application.get_env(:mondek, :notification_destinations)
      unless is_map(config) and Map.has_key?(config.destinations, id), do: Repo.rollback(:unknown)
      # Serialize only the short audit admission, including across operators.
      Repo.query!("SELECT pg_advisory_xact_lock(774091)")
      now = Monitoring.now()
      recent = DateTime.add(now, -10)
      per_destination = DateTime.add(now, -60)

      if Repo.exists?(
           from t in __MODULE__,
             where:
               t.inserted_at > ^recent or
                 (t.destination_id == ^id and t.inserted_at > ^per_destination)
         ),
         do: Repo.rollback(:limited)

      Repo.query!(
        "DELETE FROM notification_tests WHERE id IN (SELECT id FROM notification_tests ORDER BY inserted_at DESC OFFSET 999)"
      )

      {generation, _} = Application.fetch_env!(:mondek, :notification_generation)

      Repo.insert!(%__MODULE__{
        actor: actor,
        generation: generation,
        destination_id: id,
        status: "unconfirmed",
        inserted_at: now
      })
    end)
  end

  @marker "Mondek test"
  @message "Mondek test notification. No incident occurred. No action is required."

  defp deliver(test) do
    config = Application.fetch_env!(:mondek, :notification_destinations)
    target = Map.fetch!(config.destinations, test.destination_id)

    with {:ok, notice} <- synthetic(test, target, config) do
      case NotificationDelivery.deliver(notice) do
        {:ok, :smtp} -> "accepted"
        {:ok, {{_, code, _}, _, _}} when code in 200..299 -> "accepted"
        {:error, {:webhook_retry_after, _, _}} -> "rejected"
        {:ok, {{_, _, _}, _, _}} -> "rejected"
        _ -> "failed_or_ambiguous"
      end
    end
  end

  defp synthetic(test, %{type: :smtp, to: recipient}, config) do
    from = config.smtp[recipient][:from]

    message =
      Enum.join(
        [
          "From: #{from}",
          "To: #{recipient}",
          "Date: " <> Calendar.strftime(test.inserted_at, "%a, %d %b %Y %H:%M:%S +0000"),
          "Subject: Mondek test notification",
          "Message-ID: <#{test.id}@mondek.invalid>",
          "X-Mondek-Test: #{test.id}",
          "Content-Type: text/plain; charset=UTF-8",
          "",
          @message,
          "Test ID: #{test.id}",
          ""
        ],
        "\r\n"
      )

    email = %{"from" => from, "destination_id" => test.destination_id, "message" => message}
    {:ok, %{id: test.id, destination: "mailto:" <> recipient, payload: %{"email" => email}}}
  end

  defp synthetic(test, %{type: :webhook}, config) do
    address = WebhookNotification.address(config.webhook, test.destination_id)

    document = %{
      "version" => 1,
      "test" => true,
      "notification" => %{
        "id" => test.id,
        "event" => "test",
        "title" => @marker,
        "summary" => @message,
        "created_at" => DateTime.to_iso8601(test.inserted_at)
      },
      "incident" => %{
        "type" => "test",
        "id" => nil,
        "closure_reason" => nil,
        "url" => String.trim_trailing(address["public_url"], "/") <> "/notifications"
      },
      "evidence" => %{
        "health" => "TEST",
        "measured_health" => "TEST",
        "display_health" => "TEST",
        "source_at" => nil,
        "environment" => nil,
        "target" => nil,
        "scope" => @marker,
        "affected_count" => 0
      },
      "notice" => @message
    }

    body = WebhookNotification.render!(address["template"], document)

    if marked?(Jason.decode!(body)) do
      {:ok,
       %{
         id: test.id,
         destination: "webhook:" <> test.destination_id,
         payload: %{"webhook_delivery" => Map.put(address, "body", body)}
       }}
    else
      "unsafe_template"
    end
  rescue
    _ in ArgumentError -> "unsafe_template"
  end

  defp marked?(map) when is_map(map), do: Enum.any?(map, fn {_, value} -> marked?(value) end)
  defp marked?(list) when is_list(list), do: Enum.any?(list, &marked?/1)
  defp marked?(text) when is_binary(text), do: String.contains?(text, @marker)
  defp marked?(_), do: false
end
