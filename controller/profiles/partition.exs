# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run before the test alias can create, migrate or truncate anything.
config = Mondek.Repo.config()
database = System.fetch_env!("MONDEK_TEST_DATABASE")
port = System.fetch_env!("PGPORT") |> String.to_integer()

unless Mix.env() == :test and Regex.match?(~r/^mondek_ci_[a-f0-9]+_[123]_[123]$/, database) and
         config[:database] == database and config[:hostname] == "127.0.0.1" and
         config[:port] == port and is_nil(config[:url]) do
  raise "Unexpected partition database configuration"
end

Mix.Task.run("test", System.argv())
