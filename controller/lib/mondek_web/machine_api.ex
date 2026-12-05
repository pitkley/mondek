# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.MachineAPI do
  @moduledoc false
  alias MondekWeb.{API.ApiSpec, Router}

  @max_config_bytes 65_536

  def load!(path, mode \\ :gateway)

  def load!(nil, _mode), do: %{}

  def load!(path, mode) do
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, {:ok, body}} <- File.open(path, [:read, :binary, :raw], &read_private/1),
         {:ok, clients} when is_list(clients) <- Jason.decode(body, objects: :ordered_objects) do
      allowed = read_operations()
      grants = Enum.map(clients, &grant!(&1, allowed, mode))
      names = Enum.map(grants, fn {{:machine_api, name, _}, _} -> name end)
      if Enum.uniq(names) != names, do: raise("Machine API client names must be distinct")
      credential_map!(grants, mode)
    else
      _ ->
        raise "MONDEK_MACHINE_API_CONFIG_FILE must be a private readable JSON file within 64 KiB containing an array"
    end
  end

  def allowed?(%{method: "GET", host: host}, segments, operations) do
    case Phoenix.Router.route_info(Router, "GET", segments, host) do
      %{route: path, plug: controller, plug_opts: action} ->
        MapSet.member?(operations, {path, controller, action})

      _ ->
        false
    end
  end

  def allowed?(_, _, _), do: false

  defp read_private(file) do
    with {:ok, info} <- :file.read_file_info(file),
         %File.Stat{type: :regular, mode: mode, size: size} <- File.Stat.from_record(info),
         true <- Bitwise.band(mode, 0o077) == 0 and size <= @max_config_bytes,
         {:ok, bytes} when byte_size(bytes) <= @max_config_bytes <-
           :file.read(file, @max_config_bytes + 1) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  defp read_operations do
    for %{verb: :get, path: path, plug: controller, plug_opts: action} <- ApiSpec.routes(),
        into: %{} do
      {controller.open_api_operation(action).operationId, {path, controller, action}}
    end
  end

  defp grant!(%Jason.OrderedObject{values: fields}, allowed, mode) do
    with data = Map.new(fields),
         true <- length(fields) == map_size(data),
         %{"name" => name, "operations" => operations} <- data,
         true <- is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/, name),
         {:ok, credential} <- credential(data, mode),
         true <- is_list(operations) and operations != [] and Enum.uniq(operations) == operations,
         true <- Enum.all?(operations, &Map.has_key?(allowed, &1)) do
      routes = MapSet.new(operations, &Map.fetch!(allowed, &1))
      {{:machine_api, name, routes}, credential}
    else
      _ -> invalid_grant!(mode)
    end
  end

  defp grant!(_, _, mode), do: invalid_grant!(mode)

  defp credential(%{"token" => token} = data, :gateway)
       when map_size(data) == 3 and is_binary(token) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{43,128}\z/, token), do: {:ok, token}
  end

  defp credential(
         %{"audience" => audience, "client_id" => id} = data,
         {:cloudflare, operator_aud}
       )
       when map_size(data) == 4 and is_binary(audience) and is_binary(id) do
    if audience != operator_aud and Regex.match?(~r/\A[a-f0-9]{64}\z/, audience) and
         Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\.access\z/, id) do
      {:ok, {audience, id}}
    end
  end

  defp credential(_, _), do: :error

  defp credential_map!(grants, :gateway), do: Map.new(grants)

  defp credential_map!(grants, {:cloudflare, _}) do
    clients = Map.new(grants, fn {grant, identity} -> {identity, grant} end)

    if map_size(clients) != length(grants),
      do: raise("Cloudflare machine API audience and client ID pairs must be distinct")

    clients
  end

  defp invalid_grant!(:gateway) do
    raise "Each machine API client requires a name, a URL-safe ingress token, and distinct GET operation IDs"
  end

  defp invalid_grant!({:cloudflare, _}) do
    raise "Each Cloudflare machine API client requires a name, a non-operator Access audience, a service token client ID, and distinct GET operation IDs"
  end
end
