# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.OperatorSessions do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Query
  alias Mondek.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  @ttl 30 * 60
  schema "operator_sessions" do
    field :digest, :binary
    field :provider, :string
    field :issuer, :string
    field :subject, :string
    field :configuration, :binary
    field :expires, :integer
  end

  def find(token, version) when is_binary(token) and byte_size(token) == 43 do
    now = System.system_time(:second)
    digest = digest(token)

    Repo.one(
      from s in __MODULE__,
        where: s.digest == ^digest and s.configuration == ^version and s.expires > ^now
    )
  end

  def find(_, _), do: nil

  def rotate(previous_token, principal, version) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    expires = min(System.system_time(:second) + @ttl, principal.expires)

    case Repo.transact(fn ->
           removed = delete_token(previous_token)
           attrs = Map.take(principal, [:provider, :issuer, :subject])

           session =
             struct!(
               __MODULE__,
               Map.merge(attrs, %{digest: digest(token), configuration: version, expires: expires})
             )

           {:ok, {Repo.insert!(session), removed}}
         end) do
      {:ok, {session, removed}} ->
        disconnect(removed)
        {session, token}
    end
  end

  def revoke(token), do: token |> delete_token() |> disconnect()

  defp delete_token(token) when is_binary(token) and byte_size(token) == 43 do
    value = digest(token)
    {_, removed} = Repo.delete_all(from s in __MODULE__, where: s.digest == ^value, select: s.id)
    removed
  end

  defp delete_token(_), do: []

  defp disconnect(ids) do
    Enum.each(
      ids,
      &Phoenix.PubSub.broadcast(Mondek.PubSub, socket_id(&1), %Phoenix.Socket.Broadcast{
        topic: socket_id(&1),
        event: "disconnect",
        payload: %{}
      })
    )
  end

  def socket_id(id), do: "operator_session:" <> id

  def active(id, cutoff) when is_binary(id) and is_integer(cutoff) do
    now = System.system_time(:second)

    with true <- cutoff > now,
         %{version: version} <- Application.fetch_env!(:mondek, :access) do
      Repo.one(
        from s in __MODULE__,
          where: s.id == ^id and s.configuration == ^version and s.expires > ^now
      )
    else
      _ -> nil
    end
  end

  def active(_, _), do: nil

  def cleanup do
    now = System.system_time(:second)

    batch =
      from s in __MODULE__,
        where: s.expires <= ^now,
        order_by: s.expires,
        limit: 1_000,
        select: s.id

    Repo.delete_all(from s in __MODULE__, where: s.id in subquery(batch))
  end

  def same_principal?(session, principal),
    do:
      Map.take(session, [:provider, :issuer, :subject]) ==
        Map.take(principal, [:provider, :issuer, :subject])

  def actor(%__MODULE__{provider: provider, issuer: issuer, subject: subject}) do
    fingerprint = :crypto.hash(:sha256, [issuer, <<0>>, subject])
    provider <> ":" <> Base.url_encode64(fingerprint, padding: false)
  end

  defp digest(token), do: :crypto.hash(:sha256, token)
end
