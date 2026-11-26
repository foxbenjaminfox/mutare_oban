defmodule Mutare.Oban.Enqueue do
  @moduledoc """
  Mutates the **enqueue options** of an Oban job — the keyword options passed when a job is
  built (`MyWorker.new(args, max_attempts: 3, unique: [...], schedule_in: 60)`). These options
  encode the job's retry / dedup / scheduling *policy*. Changing or removing an option tests
  whether the suite detects the corresponding change in behaviour.

  ## The mutations

      max_attempts: n  (n ≠ 1)  ->  max_attempts: 1   no retries — is the retry asserted?
      unique: [...]             ->  (dropped)          dedup removed — is the dupe caught?
      schedule_in: _            ->  (dropped)          runs now, not later — is the delay asserted?
      scheduled_at: _           ->  (dropped)          runs now, not later

  Mutare's selector delivers each mutant in place. Dropping a keyword pair or substituting the
  literal `1` preserves the keyword list, including `[]` when the last pair is dropped.

  Each mutant is a `Mutare.Mutator.Mutation` tagged with the option it changes as its ignore
  variant — so `# mutare:ignore[oban_enqueue:unique]` suppresses just the dedup drop on that
  line (see `Mutare.Ignore`) — and includes a report note describing an assertion that could
  detect the change.

  ## How it matches

  `Mutare.Calls.resolved_call/1` resolves direct, aliased, and piped `new/2` calls. This mutator
  recognizes `Oban.Job.new/2` directly. For worker calls, it checks that the callee exports a
  `new/2` function and declares `Oban.Worker` or `Oban.Pro.Worker` in its compiled module
  attributes. The worker must be loadable in the Mutare process. Mutare normally compiles the
  current project before scanning its source.

  The second argument must be a literal keyword list. Both `new(args, schedule_in: 60)` and
  `new(args, [schedule_in: 60])` match.
  """

  @behaviour Mutare.Mutator

  alias Mutare.AST
  alias Mutare.Calls
  alias Mutare.Mutator.Mutation

  @job_module_key Calls.module_key(Oban.Job)
  @relevant ~w(max_attempts unique schedule_in scheduled_at)a
  @dropped ~w(unique schedule_in scheduled_at)a

  @impl Mutare.Mutator
  def name, do: :oban_enqueue

  @doc """
  The option labels for `# mutare:ignore[oban_enqueue:<label>]` — each mutant is
  tagged with the key of the option changed or removed.
  """
  @impl Mutare.Mutator
  def variants, do: @relevant

  @impl Mutare.Mutator
  def mutate(node) do
    with {module, :new, [args, options_node], rebuild} <- Calls.resolved_call(node),
         opts when is_list(opts) <- AST.unwrap_literal(options_node),
         true <- keyword?(opts),
         [_ | _] = mutations <- opts_mutations(opts),
         true <- job_builder?(module) do
      for {key, mutated} <- mutations do
        Mutation.new(rebuild.(:new, [args, replace_options(options_node, mutated)]),
          variant: key,
          note: note(key)
        )
      end
    else
      _ -> :skip
    end
  end

  defp replace_options({:__block__, meta, [_original]}, opts), do: {:__block__, meta, [opts]}
  defp replace_options(_original, opts), do: opts

  defp job_builder?(@job_module_key), do: true

  defp job_builder?(path) when is_list(path) do
    # A receiver such as `__MODULE__.Worker` can still contain AST in its alias path.
    Enum.all?(path, &is_atom/1) and job_builder?(Module.concat(path))
  end

  defp job_builder?(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :new, 2) do
      behaviours =
        module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

      Enum.any?(Mutare.Oban.worker_behaviours(), &(&1 in behaviours))
    else
      false
    end
  end

  # The guidance shown next to a surviving mutant in the report: what the weakened policy
  # means, phrased as the assertion the suite is missing.
  defp note(:max_attempts), do: "max_attempts capped to 1 — no test asserts the retry"
  defp note(:unique), do: "unique dropped — no test catches the duplicate job"
  defp note(:schedule_in), do: "schedule_in dropped — no test asserts the delay"
  defp note(:scheduled_at), do: "scheduled_at dropped — no test asserts the scheduled time"

  # Each mutation as a `{attacked_key, mutated_opts}` pair, so the caller can tag the rebuilt
  # call with the key it attacks.
  defp opts_mutations(opts) do
    drops = for key <- @dropped, has_key?(opts, key), do: {key, drop(opts, key)}
    drops ++ cap_attempts(opts)
  end

  # Remove the `key: value` pair — the option is no longer applied.
  defp drop(opts, key), do: Enum.reject(opts, &(pair_key(&1) == key))

  # `max_attempts: n` -> `max_attempts: 1`, unless already 1 (an equivalent no-op). A non-literal
  # value (`max_attempts: @retries`) is left alone — we can't prove it isn't 1.
  defp cap_attempts(opts) do
    case find(opts, :max_attempts) do
      {_key, value} ->
        case AST.literal_value(value) do
          {:ok, 1} -> []
          {:ok, _other} -> [{:max_attempts, put(opts, :max_attempts, AST.literal(1))}]
          :error -> []
        end

      nil ->
        []
    end
  end

  # ---- keyword-list helpers over Sourceror pairs `{key_node, value_node}` ----

  defp keyword?([]), do: false
  defp keyword?(opts), do: Enum.all?(opts, &pair?/1)

  defp pair?({key, _value}), do: AST.key_atom(key) != nil
  defp pair?(_node), do: false

  defp pair_key({key, _value}), do: AST.key_atom(key)
  defp pair_key(_node), do: nil

  defp has_key?(opts, key), do: Enum.any?(opts, &(pair_key(&1) == key))

  defp find(opts, key), do: Enum.find(opts, &(pair_key(&1) == key))

  defp put(opts, key, value) do
    Enum.map(opts, fn
      {k, _v} = pair -> if AST.key_atom(k) == key, do: {k, value}, else: pair
      other -> other
    end)
  end
end
