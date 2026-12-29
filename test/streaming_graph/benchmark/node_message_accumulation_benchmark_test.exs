defmodule StreamingGraph.Benchmark.NodeMessageAccumulationTest do
  @moduledoc """
  Decision benchmark for how `Node.evaluate_all_participating/1` accumulates
  per-subpattern message batches (GitHub #54, ticket sg-r9y.2).

  Fidelity: this suite benchmarks the accumulation *pattern*, not the private
  production function. The candidates are pure replicas in
  `StreamingGraph.TestSupport.NodeMessageAccumulationStrategies` — each is one
  reduce over one entry per participating subpattern that threads the node
  state and collects that subpattern's message batch. The per-subpattern
  evaluation is a cheap stand-in (a prebuilt batch plus one state update)
  because the real `Evaluator.evaluate_subpattern/3` dwarfs the accumulator it
  feeds. Inputs come from
  `StreamingGraph.TestSupport.NodeMessageAccumulationWorkload`: deterministic,
  realistically shaped `{subscriber_id, {:subpattern_answer_changed, ...}}`
  protocol messages across 1, 10, and 100 messages at fan-out 1 and 8.
  This PR makes zero production-code changes: per #54, no behavior change
  unless the data justifies one.

  Measurements are benchee native: run time, memory (allocation), and
  reductions (`reduction_time:` — benchee counts reductions inside a
  dedicated spawned process per sample and deducts the measured empty-run
  offset, which keeps whole-VM scheduler noise out of the numbers).

  Run with:

      mix test --only benchmark_decision \
        test/streaming_graph/benchmark/node_message_accumulation_benchmark_test.exs

  The console output is the deliverable (it lands in a comment on #54); the
  test body only asserts that the run completed and every candidate produced
  measurements.
  """

  use ExUnit.Case, async: false

  alias StreamingGraph.TestSupport.NodeMessageAccumulationStrategies, as: Strategies
  alias StreamingGraph.TestSupport.NodeMessageAccumulationWorkload, as: Workload

  # The benchee run legitimately needs a couple of minutes; the default test
  # timeout is 60 s (ExUnit timeout, unrelated to the benchmark tag).
  @moduletag timeout: 300_000
  @moduletag :benchmark_decision

  # The current production pattern first; the alternatives from the #48 review
  # and #54 follow in the order they were proposed.
  @candidate_accumulators [
    {"reverse_and_flatten", &Strategies.accumulate_with_reverse_and_flatten/2},
    {"append_with_plus_plus", &Strategies.accumulate_with_append/2},
    {"flat_map", &Strategies.accumulate_with_flat_map/2},
    {"flat_map_reduce", &Strategies.accumulate_with_flat_map_reduce/2}
  ]

  @message_totals [1, 10, 100]
  @fan_outs [1, 8]

  describe "correctness of the replicated candidates" do
    test "every candidate flattens messages exactly like the current strategy" do
      for {total_messages, fan_out} <- build_representative_input_scenarios() do
        evaluation_input = Workload.build_evaluation_input(total_messages, fan_out)

        {current_state, current_messages} =
          Strategies.accumulate_with_reverse_and_flatten(evaluation_input, %{})

        Enum.each(@candidate_accumulators, fn {candidate_name, accumulate} ->
          {candidate_state, candidate_messages} = accumulate.(evaluation_input, %{})

          assert candidate_messages == current_messages,
                 "#{candidate_name} reordered, duplicated, or lost messages " <>
                   "(#{total_messages} messages / #{fan_out} subpatterns)"

          assert candidate_state == current_state,
                 "#{candidate_name} accumulated different node state"
        end)
      end
    end
  end

  test "benchee run completes with measurements for every candidate and input" do
    suite = run_decision_benchmark()

    assert %Benchee.Suite{scenarios: scenarios} = suite
    assert collected_combinations(scenarios) == expected_combinations()

    # The numbers are for humans; these assertions only guarantee every
    # scenario was actually measured in all three dimensions.
    Enum.each(scenarios, fn scenario ->
      assert scenario.run_time_data.statistics.sample_size > 0,
             "no run time samples for #{scenario.job_name} / #{scenario.input_name}"

      assert scenario.memory_usage_data.statistics.sample_size > 0,
             "no memory samples for #{scenario.job_name} / #{scenario.input_name}"

      assert scenario.reductions_data.statistics.sample_size > 0,
             "no reduction samples for #{scenario.job_name} / #{scenario.input_name}"
    end)
  end

  # Runs the full A/B suite. Small measurement windows keep the whole run at a
  # couple of minutes; the numbers land in the #54 comment, not in assertions.
  defp run_decision_benchmark do
    Benchee.run(
      Map.new(@candidate_accumulators, fn {candidate_name, accumulate} ->
        {candidate_name, fn evaluation_input -> accumulate.(evaluation_input, %{}) end}
      end),
      inputs: build_benchee_inputs(),
      warmup: 1,
      time: 2,
      memory_time: 0.5,
      reduction_time: 0.5,
      parallel: 1,
      formatters: [{Benchee.Formatters.Console, extended_statistics: true}]
    )
  end

  # Deterministic benchee inputs: total messages across subpattern fan-out.
  defp build_benchee_inputs do
    Map.new(input_scenarios(), fn {total_messages, fan_out} ->
      {Workload.build_input_label(total_messages, fan_out),
       Workload.build_evaluation_input(total_messages, fan_out)}
    end)
  end

  defp input_scenarios do
    for total_messages <- @message_totals, fan_out <- @fan_outs do
      {total_messages, fan_out}
    end
  end

  # The benchmark grid plus uneven splits, so order preservation is exercised
  # where messages and subpatterns do not divide evenly.
  defp build_representative_input_scenarios do
    input_scenarios() ++ [{2, 2}, {7, 3}, {5, 8}, {8, 8}]
  end

  # Every candidate × input combination benchee must report.
  defp expected_combinations do
    for {candidate_name, _accumulate} <- @candidate_accumulators,
        {total_messages, fan_out} <- input_scenarios() do
      {candidate_name, Workload.build_input_label(total_messages, fan_out)}
    end
    |> Enum.sort()
  end

  defp collected_combinations(scenarios) do
    scenarios
    |> Enum.map(fn scenario -> {scenario.job_name, scenario.input_name} end)
    |> Enum.sort()
  end
end
