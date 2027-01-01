# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationInventoryFixture do
  import Mondek.Fixtures, only: [at: 0]
  alias Mondek.{Assignment, Configuration, Repo, ResultStream}

  @field %{
    "values" => ~w(ample low full),
    "max_age_seconds" => 300,
    "transitions" => [~w(ample low), ~w(low full)]
  }
  @current %{"space" => @field, "inodes" => @field}
  @desired Map.put(@current, "space", %{@field | "max_age_seconds" => 120})
  def schemas, do: {@current, @desired}

  def seed(mode, count, context \\ false) do
    true = mode in ~w(plain declared pending)

    if context do
      for schema <- [@current, @desired] do
        :ok =
          Mondek.OutputContext.inventory(
            [%{"outputs" => [%{"key" => "capacity", "context" => schema}]}],
            :context_v1
          )
      end
    end

    template = Repo.get!(Assignment, "10000000-0000-4000-8000-000000000001")

    fields =
      for n <- 1..16,
          into: %{},
          do:
            {"limit_#{n}",
             %{
               "type" => "integer",
               "label" => "Threshold #{n}",
               "minimum" => 0,
               "maximum" => 10000
             }}

    params = Map.new(fields, fn {name, _} -> {name, 80} end)

    for indexes <- Enum.chunk_every(1..count, 250) do
      rows =
        for n <- indexes do
          id = Ecto.UUID.generate()

          a = %{
            template
            | id: id,
              source_key: id,
              label: "Service #{n}",
              parameter_schema: %{"fields" => fields},
              params: params,
              source_defaults: params
          }

          if mode == "plain" do
            a
          else
            output = Map.put(hd(a.outputs), "urgency", %{"crit" => "immediate"})

            Map.merge(a, %{
              context_admitted: context,
              urgency_admitted: true,
              check_urgency: %{"warn" => "routine"},
              outputs: [if(context, do: Map.put(output, "context", @desired), else: output)],
              desired_generation: if(mode == "pending", do: 2, else: 1)
            })
          end
        end

      Repo.insert_all(Assignment, Enum.map(rows, &Map.take(&1, Assignment.__schema__(:fields))))

      Repo.insert_all(
        Configuration,
        for a <- rows, g <- 1..a.desired_generation do
          defn = Mondek.Inventory.definition(a)

          defn =
            if g == a.desired_generation,
              do: defn,
              else: Map.put(defn, "urgency", %{"warn" => "immediate"})

          defn =
            if context and g != a.desired_generation,
              do: put_in(defn, ["outputs", Access.at(0), "context"], @current),
              else: defn

          %{assignment_id: a.id, generation: g, params: params, definition: defn, saved_at: at()}
        end
      )

      Repo.insert_all(
        ResultStream,
        for(
          a <- rows,
          do: %{
            assignment_id: a.id,
            admission_generation: 1,
            result_key: "capacity",
            label: a.label,
            target: hd(a.outputs)["target"]
          }
        )
      )
    end

    for table <- ~w(assignments configurations result_streams),
        do: Repo.query!("ANALYZE " <> table)
  end
end
