# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(Mondek.Repo, :auto)

if report = System.get_env("MONDEK_PARTITION_REPORT") do
  ExUnit.configure(failures_manifest_file: report <> ".failures")
end
