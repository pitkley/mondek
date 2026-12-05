# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
{:ok, _} = Application.ensure_all_started(:ssl)
:ok = :public_key.cacerts_load(System.fetch_env!("MONDEK_LOCAL_CA"))
Logger.configure(level: :warning)
config = Application.fetch_env!(:mondek, MondekWeb.Endpoint)
Application.put_env(:mondek, MondekWeb.Endpoint, Keyword.put(config, :server, true))
{:ok, _} = Application.ensure_all_started(:mondek)
Mondek.Fixtures.seed_source_checks()
Mondek.Fixtures.connect()
Mondek.Fixtures.ingest(Mondek.Fixtures.measurement("CRIT"))
IO.puts("Synthetic Mondek origin ready")
Process.sleep(:infinity)
