defmodule StreamingGraph.Testing.SweepOracle do
  @moduledoc """
  The pre-sg-eok reference expansion lowering: repeated text-order passes
  over the not-yet-lowered edges (ARCHITECTURE.md section 10.5 rule 5 as
  written before the BFS worklist landed in PR #157).

  The library ships only the BFS drain; this oracle keeps the old algorithm
  runnable so the property test in `decypher_one_shot_test.exs` can run both
  side by side and assert they agree on what they lower. The two may differ
  in step order and in which edge of a cycle expands versus checks, so the
  comparison is on what each lowers, not the order.
  """

  alias StreamingGraph.Cypher.Normalizer.Decypher.BFS
  alias StreamingGraph.Cypher.Normalizer.Decypher.Pattern
  alias StreamingGraph.OneShot.Plan

  @doc """
  Lowers the expansion by text-order passes: each pass visits every
  not-yet-lowered edge and lowers the first edge visited with at least one
  bound endpoint; a pass that lowers nothing scan-anchors the first unbound
  variable in pattern order and the passes continue.
  """
  @spec lower_expansion([Pattern.edge()], [String.t()], MapSet.t(String.t())) ::
          {[Plan.step()], MapSet.t(String.t())}
  def lower_expansion(edges, collect_variables_in_text_order, bindings) do
    sweep_pass(edges, collect_variables_in_text_order, %{steps: [], bindings: bindings})
  end

  # One pass over the pending edges in text order; recursion continues until
  # every edge is lowered and every variable is bound.
  @spec sweep_pass([Pattern.edge()], [String.t()], %{
          optional(:unbound) => [String.t()],
          steps: [Plan.step()],
          bindings: MapSet.t(String.t())
        }) :: {[Plan.step()], MapSet.t(String.t())}
  defp sweep_pass(pending_edges, collect_variables_in_text_order, state) do
    {pass_steps, bindings_after_pass, remaining} =
      Enum.reduce(pending_edges, {[], state.bindings, []}, fn edge,
                                                              {steps_acc, bindings_acc,
                                                               remaining_acc} ->
        case BFS.expand_for_edge(edge, bindings_acc) do
          {:bind, step, variable} ->
            {steps_acc ++ [step], MapSet.put(bindings_acc, variable), remaining_acc}

          {:check, step} ->
            {steps_acc ++ [step], bindings_acc, remaining_acc}

          :none ->
            {steps_acc, bindings_acc, remaining_acc ++ [edge]}
        end
      end)

    state_after_pass = %{steps: state.steps ++ pass_steps, bindings: bindings_after_pass}

    unbound =
      Enum.reject(collect_variables_in_text_order, &MapSet.member?(bindings_after_pass, &1))

    cond do
      remaining == [] and unbound == [] ->
        {state_after_pass.steps, state_after_pass.bindings}

      pass_steps != [] ->
        sweep_pass(remaining, collect_variables_in_text_order, state_after_pass)

      true ->
        scan_unbound(
          remaining,
          collect_variables_in_text_order,
          Map.put(state_after_pass, :unbound, unbound)
        )
    end
  end

  # Scans the first unbound variable in pattern order and runs the next pass.
  # An edge left pending by a no-progress pass has two unbound endpoints, so
  # the unbound list is never empty here; the catch-all keeps the function
  # total.
  @spec scan_unbound([Pattern.edge()], [String.t()], %{
          optional(:unbound) => [String.t()],
          steps: [Plan.step()],
          bindings: MapSet.t(String.t())
        }) :: {[Plan.step()], MapSet.t(String.t())}
  defp scan_unbound(
         remaining,
         collect_variables_in_text_order,
         %{unbound: [variable | _rest]} = state
       ) do
    scanned = %{
      state
      | steps: state.steps ++ [{:anchor, variable, :scan}],
        bindings: MapSet.put(state.bindings, variable)
    }

    sweep_pass(remaining, collect_variables_in_text_order, scanned)
  end

  defp scan_unbound(_remaining, _collect_variables_in_text_order, state),
    do: {state.steps, state.bindings}
end
