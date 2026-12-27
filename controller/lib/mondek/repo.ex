# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo do
  use Ecto.Repo, otp_app: :mondek, adapter: Ecto.Adapters.Postgres

  @doc """
  Prepare a fixed SQL literal once per connection. Only values in the
  parameter list may vary. A SQL change gets a new name on rolling upgrades.
  """
  defmacro cached_query!(sql, params \\ []) when is_binary(sql) do
    name = "mondek_" <> Base.url_encode64(:crypto.hash(:sha256, sql), padding: false)

    quote do
      Mondek.Repo.query!(unquote(sql), unquote(params), cache_statement: unquote(name))
    end
  end
end
