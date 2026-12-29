# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextEvidenceTest do
  use Mondek.DataCase, async: false
  alias Mondek.{ContextEvidence, ResultStream}
  alias Mondek.ContextEvidence.Transition

  @start ~U[2026-12-29 10:00:00.000000Z]
  @output %{
    "context" => %{
      "copy" => %{
        "max_age_seconds" => 900,
        "values" => ["verified", "unavailable"],
        "transitions" => [["verified", "unavailable"]]
      }
    }
  }

  setup do
    {:ok, stream: Repo.one!(from s in ResultStream, where: s.result_key == "capacity")}
  end

  defp t(seconds), do: DateTime.add(@start, seconds)

  defp observe(s, seq, seconds, value, options \\ []) do
    observation = %Observation{
      id: Ecto.UUID.generate(),
      sequence: seq,
      generation: options[:generation] || 1,
      disposition: options[:disposition] || "current",
      evaluated_at: t(seconds)
    }

    result =
      case value do
        nil ->
          nil

        %{} = item ->
          item

        code ->
          %{
            "health" => "CRIT",
            "source_at" => DateTime.to_iso8601(t(seconds)),
            "context" => %{
              "copy" => %{"value" => code, "valid_until" => DateTime.to_iso8601(t(seconds + 900))}
            }
          }
      end

    results = if result, do: [Map.put(result, "key", s.result_key)], else: []

    ContextEvidence.observe_all!(
      [s],
      %{observation | payload: %{"results" => results}},
      %{"outputs" => [Map.put(options[:output] || @output, "key", s.result_key)]},
      options[:freshness] || 3600,
      t(options[:now] || seconds)
    )
  end

  defp current(s, seconds) do
    [e] = ContextEvidence.current([s.id], t(seconds))
    e
  end

  test "declared edges compare consecutive codes even when an intermediate change was quiet", %{
    stream: s
  } do
    output =
      @output
      |> put_in(["context", "copy", "values"], ~w(ample medium low))
      |> put_in(["context", "copy", "transitions"], [["ample", "low"]])

    assert [%{material_revision: 1}] = observe(s, 1, 0, "ample", output: output)
    assert [] = observe(s, 2, 1, "medium", output: output)
    assert [] = observe(s, 3, 2, "low", output: output)
    assert current(s, 2).value == "low"
    assert [] = observe(s, 4, 3, "ample", output: output)
    assert [%{material_revision: 2}] = observe(s, 5, 4, "low", output: output)
  end

  test "an overdue boundary survives an equivalent refresh at equality and after downtime", %{
    stream: s
  } do
    assert [%{kind: "measurement", material_revision: 1}] = observe(s, 1, 0, "verified")
    assert current(s, 899).value == "verified"
    assert current(s, 900).value == nil
    assert Repo.aggregate(Transition, :count) == 1

    assert [
             %{kind: "expired", material_revision: 2, version: 1},
             %{kind: "measurement", material_revision: 3, version: 2}
           ] = observe(s, 2, 900, "verified")

    assert [expired, refreshed] = observe(s, 3, 1860, "verified")
    assert expired.effective_at == t(1800)
    assert expired.recorded_at == t(1860)
    assert expired.id < refreshed.id
    assert current(s, 1860).material_revision == 5
    assert ContextEvidence.expire!([s.id], t(1860)) == []
  end

  test "missing and deferred outputs cannot extend freshness or cause early expiry", %{stream: s} do
    observe(s, 1, 0, "verified", freshness: 12.5)
    assert [] == observe(s, 2, 2, nil)
    assert [] == observe(s, 3, 3, %{"health" => "UNKNOWN"})
    assert [] == observe(s, 4, 4, %{"health" => "UNKNOWN", "deferral" => %{}})
    assert [] == observe(s, 5, 5, "unavailable", disposition: "historical")
    assert [] == observe(s, 6, 6, "unavailable", generation: 2)
    assert [] == observe(s, 7, 10, "unavailable", now: 7)
    expiry = DateTime.add(@start, 12_500_000, :microsecond)
    assert current(s, 12).expires_at == expiry
    assert current(s, 12).version == 1
    assert [e] = ContextEvidence.expire!([s.id], expiry)
    assert e.effective_at == expiry
    assert e.kind == "expired"
    assert [] == ContextEvidence.expire!([s.id], t(13))
    assert current(s, 13).expires_at == nil
  end

  test "source regression clears, ties follow sequence, only declared edges are material", %{
    stream: s
  } do
    observe(s, 1, 10, "verified")
    assert [%{value: nil}] = observe(s, 2, 8, "verified", now: 11)
    assert [] == observe(s, 3, 9, "verified", now: 12)
    assert current(s, 12).source_at == t(10)
    assert [%{value: "verified"}] = observe(s, 4, 10, "verified", now: 12)
    assert [] == observe(s, 4, 10, "unavailable", now: 12)
    assert [%{value: "unavailable"}] = observe(s, 5, 10, "unavailable", now: 13)
    assert [] == observe(s, 6, 10, "verified", now: 14)
    assert %{value: "verified", material_revision: 4} = current(s, 14)
    assert [%{value: nil}] = observe(s, 7, 15, %{"health" => "CRIT"})
    assert [] == observe(s, 8, 15, "verified", now: 915)
    assert is_nil(current(s, 915).value)
  end

  test "retirement and generation changes consume existing deadlines and clear old rows", %{
    stream: s
  } do
    observe(s, 1, 0, "verified")
    assert [%{kind: "invalidated"}] = ContextEvidence.invalidate!([s.id], t(1))
    assert ContextEvidence.current([s.id], t(1)) == []
    observe(s, 2, 1, "verified", generation: 2)
    assert [%{kind: "expired", generation: 2}] = ContextEvidence.invalidate!([s.id], t(901))
    assert ContextEvidence.current([s.id], t(901)) == []
  end

  test "partial collection advances only emitted context, using the earlier declared end", %{
    stream: s
  } do
    sibling =
      Repo.insert!(%ResultStream{
        assignment_id: s.assignment_id,
        result_key: "second",
        label: "Second",
        target: s.target
      })

    observe(s, 1, 0, "verified")
    observe(sibling, 1, 0, "verified")
    streams = [s, sibling]
    outputs = Enum.map(streams, &Map.put(@output, "key", &1.result_key))

    result = %{
      "key" => s.result_key,
      "health" => "CRIT",
      "context" => %{
        "copy" => %{"value" => "unavailable", "valid_until" => "2026-12-29T10:00:15Z"}
      }
    }

    o = %Observation{
      id: Ecto.UUID.generate(),
      sequence: 2,
      generation: 1,
      disposition: "current",
      evaluated_at: t(12),
      payload: %{"complete" => false, "results" => [result]}
    }

    assert [transition] =
             ContextEvidence.observe_all!(streams, o, %{"outputs" => outputs}, 12, t(13))

    assert transition.observation_id == o.id
    assert current(s, 13).expires_at == t(15)
    assert current(s, 13).source_at == t(12)
    assert current(sibling, 13).expires_at == t(900)
    assert current(sibling, 13).value == "verified"
    assert [%{kind: "expired"}] = ContextEvidence.expire!([s.id, sibling.id], t(15))
  end

  test "rollback preserves timer, transition tail is bounded", %{stream: s} do
    observe(s, 1, 0, "verified")

    assert {:error, :abort} =
             Repo.transaction(fn ->
               ContextEvidence.expire!([s.id], t(900))
               Repo.rollback(:abort)
             end)

    assert current(s, 899).value == "verified"
    for i <- 2..70, do: observe(s, i, 900 * (i - 1), "verified")
    assert Repo.aggregate(Transition, :count) == 64
    assert Repo.aggregate(ContextEvidence, :count) == 1
    assert %DateTime{} = ContextEvidence.now!()
  end
end
