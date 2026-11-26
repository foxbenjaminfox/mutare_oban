defmodule Mutare.Oban.EnqueueTest do
  use ExUnit.Case, async: true

  import Mutare.Test

  defmodule Worker do
    use Oban.Worker

    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  defmodule OtherConstructor do
    def new(args, opts), do: {args, opts}
  end

  defmodule ConstructorMacro do
    defmacro new(_args, opts) do
      if Keyword.fetch!(opts, :max_attempts) < 2 do
        raise ArgumentError, "max_attempts must be at least 2"
      end

      quote do: :ok
    end
  end

  @mutators [Mutare.Oban.Enqueue]
  @worker inspect(Worker)

  defp enqueue(src), do: diffs_for(src, @mutators, :oban_enqueue)
  defp mutateds(src), do: enqueue(src) |> Enum.map(fn {_original, mutated} -> mutated end)

  defp jobs(call) do
    """
    defmodule MyApp.Jobs do
      def schedule(id) do
        #{call}
      end
    end
    """
  end

  test "caps max_attempts to 1, drops unique and schedule_in" do
    muts =
      mutateds(
        jobs("#{@worker}.new(%{id: id}, max_attempts: 5, unique: [period: 60], schedule_in: 30)")
      )

    assert Enum.any?(muts, &(&1 =~ "max_attempts: 1"))
    assert Enum.any?(muts, &(not (&1 =~ "unique")))
    assert Enum.any?(muts, &(not (&1 =~ "schedule_in")))
    assert length(muts) == 3
  end

  test "drops scheduled_at" do
    muts = mutateds(jobs("#{@worker}.new(%{}, scheduled_at: at, max_attempts: 1)"))

    # max_attempts is already 1 (no-op, skipped), so the only mutation is dropping scheduled_at:
    # the rebuilt call keeps max_attempts but no longer mentions scheduled_at.
    assert [mutated] = muts
    assert mutated =~ "max_attempts: 1"
    refute mutated =~ "scheduled_at"
  end

  test "does not cap max_attempts when it is already 1 (equivalent no-op avoided)" do
    muts = mutateds(jobs("#{@worker}.new(%{}, max_attempts: 1)"))
    assert muts == []
  end

  test "dropping the only option leaves a valid empty keyword list" do
    for options <- ["unique: [period: 60]", "[unique: [period: 60]]"] do
      src = jobs("#{@worker}.new(%{id: id}, #{options})")

      assert mutateds(src) == ["#{@worker}.new(%{id: id}, [])"]
      assert_metamutant_compiles(src, @mutators)
    end
  end

  test "matches the piped form (args |> Worker.new(opts))" do
    src = jobs("%{id: id} |> #{@worker}.new(max_attempts: 5, schedule_in: 30)")
    muts = mutateds(src)

    assert Enum.any?(muts, &(&1 =~ "max_attempts: 1"))
    assert Enum.any?(muts, &(not (&1 =~ "schedule_in")))
    assert length(muts) == 2
    assert_metamutant_compiles(src, @mutators)
  end

  test "bracketed options match bare keywords in direct and piped calls" do
    options = "max_attempts: 5, schedule_in: 30"

    for call <- ["#{@worker}.new(%{id: id}, ", "%{id: id} |> #{@worker}.new("] do
      bare = jobs("#{call}#{options})")
      bracketed = jobs("#{call}[#{options}])")

      bare_mutants = mutateds(bare)
      assert [_, _] = bare_mutants
      assert mutateds(bracketed) == bare_mutants

      assert_metamutant_compiles(bracketed, @mutators)
    end
  end

  test "matches an aliased worker module and keeps the written form" do
    src = """
    defmodule MyApp.Jobs do
      alias #{@worker}
      def schedule(id), do: Worker.new(%{id: id}, schedule_in: 60)
    end
    """

    assert mutateds(src) == ["Worker.new(%{id: id}, [])"]
  end

  test "matches Oban.Job.new/2 directly" do
    src = jobs("Oban.Job.new(%{id: id}, worker: #{@worker}, schedule_in: 60)")

    assert mutateds(src) == ["Oban.Job.new(%{id: id}, worker: #{@worker})"]
  end

  test "skips non-worker constructors and modules unavailable to Mutare" do
    assert enqueue(jobs("#{inspect(OtherConstructor)}.new(%{id: id}, max_attempts: 5)")) == []
    assert enqueue(jobs("MyApp.UnavailableWorker.new(%{id: id}, max_attempts: 5)")) == []
    assert enqueue(jobs("__MODULE__.UnavailableWorker.new(%{id: id}, max_attempts: 5)")) == []
  end

  test "skips unrelated constructor macros whose options are checked at compile time" do
    macro_module = inspect(ConstructorMacro)

    src = """
    defmodule MyApp.Jobs do
      require #{macro_module}

      def schedule(id), do: #{macro_module}.new(%{id: id}, max_attempts: 3)
    end
    """

    assert enqueue(src) == []
    assert_metamutant_compiles(src, @mutators)
  end

  test "does not fire on a keyword list with no Oban-distinctive key" do
    src = """
    defmodule Plain do
      def opts, do: [timeout: 5_000, label: :foo]
    end
    """

    assert enqueue(src) == []
  end

  test "leaves a non-literal max_attempts alone" do
    muts = mutateds(jobs("#{@worker}.new(%{}, max_attempts: @retries, unique: [period: 60])"))

    # @retries can't be proven ≠ 1, so only the unique drop fires.
    assert length(muts) == 1
    assert Enum.all?(muts, &(not (&1 =~ "unique")))
  end

  test "every mutant compiles" do
    src =
      jobs("#{@worker}.new(%{id: id}, max_attempts: 5, unique: [period: 60], schedule_in: 30)")

    assert_metamutant_compiles(src, @mutators)
  end

  describe "variant tags and notes" do
    test "declares the attacked-option vocabulary" do
      assert Mutare.Oban.Enqueue.variants() ==
               ~w(max_attempts unique schedule_in scheduled_at)a
    end

    test "each mutant is tagged with the option it attacks and carries a survivor note" do
      src = jobs("#{@worker}.new(%{id: id}, max_attempts: 5, unique: [period: 60])")
      result = Mutare.transform_string(src, mutators: @mutators)

      by_variant = Map.new(result.mutants, &{&1.variant, &1})

      assert %{mutated_code: capped, note: retry_note} = by_variant[["max_attempts"]]
      assert capped =~ "max_attempts: 1"
      assert retry_note =~ "retry"

      assert %{mutated_code: dropped, note: dedup_note} = by_variant[["unique"]]
      refute dropped =~ "unique"
      assert dedup_note =~ "duplicate"
    end

    test "schedule_in and scheduled_at mutants carry their option labels and notes" do
      src = jobs("#{@worker}.new(%{id: id}, schedule_in: 30, scheduled_at: any)")
      result = Mutare.transform_string(src, mutators: @mutators)

      by_variant = Map.new(result.mutants, &{&1.variant, &1})

      assert %{note: delay_note} = by_variant[["schedule_in"]]
      assert delay_note =~ "delay"

      assert %{note: at_note} = by_variant[["scheduled_at"]]
      assert at_note =~ "scheduled"
    end

    test "[oban_enqueue:unique] suppresses only the dedup drop" do
      src =
        jobs(
          "#{@worker}.new(%{id: id}, max_attempts: 5, unique: [period: 60]) " <>
            "# mutare:ignore[oban_enqueue:unique]"
        )

      result = Mutare.transform_string(src, mutators: @mutators)

      ignored? = Map.new(result.mutants, &{&1.variant, &1.ignored})

      assert ignored?[["unique"]] == true
      assert ignored?[["max_attempts"]] == false
    end
  end
end
