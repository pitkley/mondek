# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule MondekWeb.OutputContextAPITest do
  use Mondek.DataCase, async: false
  import Phoenix.ConnTest
  import OpenApiSpex.TestAssertions
  alias Mondek.CoverageFixtures, as: F
  alias Mondek.{Configuration, Inventory, Observation}

  @endpoint MondekWeb.Endpoint
  @moduletag :empty_source_fixture
  @inventory "/api/v1/runner/inventory"
  @observations "/api/v1/runner/observations"
  @control "/api/v1/runner/control"
  @feature "notification_context_v1"
  @suffix "/context-v1"
  @fixture Path.expand("../../../contracts/v1/output_context.json", __DIR__)

  setup do
    fixture = File.read!(@fixture) |> Jason.decode!()
    plain = F.publication([F.candidate(F.check())])

    declared =
      put_in(
        plain,
        ["checks", Access.at(0), "outputs", Access.at(0), "context"],
        fixture["schema"]
      )

    control = control(Map.take(plain, ~w(installation_id session_id boot)))
    {:ok, plain: plain, declared: declared, control: control, fixture: fixture}
  end

  test "context and urgency share a versioned inventory path and require explicit preparation",
       ctx do
    mixed = put_in(ctx.declared, ["checks", Access.at(0), "urgency"], %{"crit" => "immediate"})
    for p <- [@inventory, @inventory <> "/urgency-v1"], do: request(p, mixed, 422)
    request(@inventory <> @suffix, ctx.plain, 422)
    receipt = request(@inventory <> @suffix, mixed)
    assert receipt["admitted_features"] == [@feature, "notification_urgency_v1"]
    assert request(@inventory <> @suffix, mixed) == receipt
    [a] = request(@control, ctx.control)["assignments"]
    assert a["context_admitted"]
    assert hd(a["outputs"])["context"] == ctx.fixture["schema"]
    prepared = %{ctx.control | "prepared" => %{a["id"] => 1}}
    assert request(@control, prepared)["authorized"] == %{}

    assert request(@control, Map.put(prepared, "features", [@feature]))["authorized"] ==
             prepared["prepared"]

    assert request(@control, prepared)["authorized"] == %{}
    assert Repo.one!(Assignment).desired_generation == 1
  end

  test "the context inventory path accepts through 4 MiB", ctx do
    body = Jason.encode!(ctx.declared)
    padded = body <> :binary.copy(" ", 4_194_304 - byte_size(body))
    assert request(@inventory <> @suffix, padded)["accepted_checks"] == 1
    request(@inventory <> @suffix, padded <> " ", 413)
  end

  test "shared negative declarations and aggregate schema bytes are rejected before writes",
       ctx do
    field = ctx.fixture["schema"]["restore_point"]

    for schema <-
          ctx.fixture["invalid_schemas"] ++
            [
              nil,
              %{},
              false,
              %{"x" => Map.put(field, "extra", 1)},
              %{"x" => %{field | "transitions" => [["verified", "verified"]]}}
            ] do
      payload =
        put_in(ctx.declared, ["checks", Access.at(0), "outputs", Access.at(0), "context"], schema)

      assert {:error, {:invalid, _}} = Inventory.reconcile(payload, at(), :context_v1)
    end

    codes = for i <- 1..16, do: "long_code_#{i}"

    field = %{
      field
      | "values" => codes,
        "transitions" => for(a <- codes, b <- codes, a != b, do: [a, b])
    }

    schema = Map.new(1..4, &{"key_#{&1}", field})
    assert byte_size(Jason.encode!(schema)) > 16_384

    payload =
      put_in(ctx.declared, ["checks", Access.at(0), "outputs", Access.at(0), "context"], schema)

    assert {:error, {:invalid, _}} = Inventory.reconcile(payload, at(), :context_v1)
    assert Repo.aggregate(Assignment, :count) == 0
  end

  test "only authorized cutover fences current evidence, even across replay", ctx do
    {a, r} = authorized(ctx)
    source = DateTime.utc_now()
    time = DateTime.to_iso8601(source)

    r =
      %{r | "started_at" => time, "evaluated_at" => time}
      |> put_in(["results", Access.at(0), "source_at"], time)
      |> put_in(
        ["results", Access.at(0), "context", "restore_point", "valid_until"],
        DateTime.to_iso8601(DateTime.add(source, 60))
      )

    assert [%{"disposition" => "current"}] = upload(ctx, [r])
    row = Repo.one!(Mondek.ContextEvidence)
    assert row.value == "verified"
    assert row.expires_at == DateTime.add(source, 12)
    request(@inventory, %{ctx.plain | "inventory_revision" => 2})
    assert [%{"disposition" => "duplicate"}] = upload(ctx, [r])
    assert Repo.one!(Mondek.ContextEvidence) == row
    prepared = %{ctx.control | "prepared" => %{a["id"] => 2}}
    assert request(@control, prepared)["authorized"] == prepared["prepared"]
    refute Repo.one(Mondek.ContextEvidence)

    assert [%{"disposition" => "historical"}] =
             upload(ctx, [%{r | "id" => Ecto.UUID.generate(), "sequence" => 8}])

    refute Repo.one(Mondek.ContextEvidence)

    assert [["measurement"], ["invalidated"]] =
             Repo.query!("SELECT kind FROM output_context_transitions ORDER BY id").rows
  end

  test "stored generation validates each result before replay even after evidence expires", ctx do
    {a, r} = authorized(ctx)
    assert [%{"disposition" => "rejected"}] = upload(ctx, [r], @observations)
    assert [%{"disposition" => "current"}] = upload(ctx, [r])
    assert Repo.get!(Observation, r["id"]).payload == r

    for context <- ctx.fixture["invalid_contexts"] ++ [nil, %{}, false] do
      invalid = put_in(r, ["results", Access.at(0), "context"], context)
      assert [%{"disposition" => "rejected"}] = upload(ctx, [invalid])
    end

    changed =
      put_in(r, ["results", Access.at(0), "context", "restore_point", "value"], "unavailable")

    assert [%{"disposition" => "conflict"}] = upload(ctx, [changed])

    assert [%{"disposition" => "duplicate", "original_disposition" => "current"}] =
             upload(ctx, [r])

    request(@inventory, %{ctx.plain | "inventory_revision" => 2})
    assert request(@control, %{ctx.control | "active" => %{a["id"] => 1}})["authorized"] == %{}
    refute Repo.one!(Assignment).active_generation

    assert request(@control, Map.put(ctx.control, "features", [@feature]))["authorized"] == %{
             a["id"] => 1
           }

    prepared = %{ctx.control | "prepared" => %{a["id"] => 2}}
    assert request(@control, prepared)["authorized"] == prepared["prepared"]
    assert [%{"disposition" => "duplicate"}] = upload(ctx, [r])

    assert [%{"disposition" => "historical"}] =
             upload(ctx, [%{r | "id" => Ecto.UUID.generate(), "sequence" => 8}])

    next = %{r | "id" => Ecto.UUID.generate(), "sequence" => 9, "generation" => 2}
    assert [%{"disposition" => "rejected"}] = upload(ctx, [next])
    assert [%{"disposition" => "rejected"}] = upload(ctx, [next], @observations)
    assert [%{"disposition" => "current"}] = upload(ctx, [strip(next)], @observations)
  end

  test "context-free reports, partial failures and invalid evidence have independent dispositions",
       ctx do
    {_, r} = authorized(ctx)
    assert [%{"disposition" => "rejected"}] = upload(ctx, [strip(r)], @observations)

    bad =
      put_in(
        r,
        ["results", Access.at(0), "context", "restore_point", "valid_until"],
        "2026-12-29T10:00:00.0000000Z"
      )

    partial = %{r | "id" => Ecto.UUID.generate(), "complete" => false, "sequence" => 8}
    missing = %{partial | "id" => Ecto.UUID.generate(), "results" => [], "sequence" => 9}
    bare = %{strip(r) | "id" => Ecto.UUID.generate(), "sequence" => 10}

    assert Enum.map(upload(ctx, [bad, partial, missing, bare]), & &1["disposition"]) ==
             ~w(rejected current current current)

    assert Repo.aggregate(Observation, :count) == 3
  end

  test "generation marker repair never reinterprets a pre-upgrade raw context key", ctx do
    {a, r} = authorized(ctx)
    old = Repo.get_by!(Configuration, assignment_id: a["id"], generation: 1)

    old
    |> Ecto.Changeset.change(definition: Map.delete(old.definition, "context_admitted"))
    |> Repo.update!()

    assert [%{"disposition" => "rejected"}] = upload(ctx, [r])
    for _ <- 1..2, do: request(@inventory <> @suffix, ctx.declared)
    assert Repo.one!(Assignment).desired_generation == 2

    assert Repo.get_by!(Configuration, assignment_id: a["id"], generation: 2).definition[
             "context_admitted"
           ]

    refute Repo.get_by!(Configuration, assignment_id: a["id"], generation: 1).definition[
             "context_admitted"
           ]
  end

  defp strip(r), do: update_in(r, ["results", Access.all()], &Map.delete(&1, "context"))

  defp authorized(ctx) do
    assert request(@inventory <> @suffix, ctx.declared)["admitted_features"] == [@feature]
    [a] = request(@control, ctx.control)["assignments"]

    request(
      @control,
      Map.merge(ctx.control, %{"features" => [@feature], "prepared" => %{a["id"] => 1}})
    )

    time = ctx.fixture["source_at"]

    r =
      report(Map.take(ctx.control, ~w(installation_id session_id)))
      |> Map.merge(%{"assignment_id" => a["id"], "started_at" => time, "evaluated_at" => time})
      |> update_in(
        ["results", Access.at(0)],
        &Map.merge(&1, %{
          "key" => "health",
          "source_at" => time,
          "context" => ctx.fixture["context"]
        })
      )

    {a, r}
  end

  defp upload(ctx, reports, path \\ @observations <> @suffix) do
    response =
      request(path, envelope(reports, Map.take(ctx.control, ~w(installation_id session_id))))

    if path != @observations, do: assert(response["admitted_features"] == [@feature])
    response["dispositions"]
  end

  defp request(path, payload, status \\ 200) do
    body = if is_binary(payload), do: payload, else: Jason.encode!(payload)

    conn =
      build_conn()
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> post(path, body)

    response = json_response(conn, status)
    if status == 200, do: assert_operation_response(conn)
    response
  end
end
