# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.MachineAPI do
  @moduledoc false
  alias MondekWeb.{API.ApiSpec, Router}

  @max_config_bytes 65_536

  def load!(nil), do: %{}

  def load!(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, {:ok, body}} <- File.open(path, [:read, :binary, :raw], &read_private/1),
         {:ok, clients} when is_list(clients) <- Jason.decode(body, objects: :ordered_objects) do
      allowed = read_operations()
      grants = Enum.map(clients, &grant!(&1, allowed))
      names = Enum.map(grants, fn {{:machine_api, name, _}, _} -> name end)
      if Enum.uniq(names) != names, do: raise("Machine API client names must be distinct")
      Map.new(grants)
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

  defp grant!(%Jason.OrderedObject{values: fields}, allowed) when length(fields) == 3 do
    with %{"name" => name, "token" => token, "operations" => operations} <- Map.new(fields),
         true <- is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z/, name),
         true <- is_binary(token) and Regex.match?(~r/\A[A-Za-z0-9_-]{43,128}\z/, token),
         true <- is_list(operations) and operations != [] and Enum.uniq(operations) == operations,
         true <- Enum.all?(operations, &Map.has_key?(allowed, &1)) do
      routes = MapSet.new(operations, &Map.fetch!(allowed, &1))
      {{:machine_api, name, routes}, token}
    else
      _ -> invalid_grant!()
    end
  end

  defp grant!(_, _), do: invalid_grant!()

  defp invalid_grant! do
    raise "Each machine API client requires a name, a URL-safe ingress token, and distinct GET operation IDs"
  end
end
