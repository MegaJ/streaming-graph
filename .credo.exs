%{
  configs: [
    %{
      name: "default",
      plugins: [{ExSlop, []}],
      checks: [
        {Credo.Check.Design.AliasUsage, false},
        {Credo.Check.Design.TagTODO, false},
        {Credo.Check.Refactor.FunctionArity, max_arity: 3},
        {Credo.Check.Readability.ImplTrue, []},
        # The codec's `finite?/1` compares a float to itself deliberately: NaN
        # is the only non-finite float state detectable on the BEAM (a
        # self-inequality idiom, persistence.md section 9.3).
        {Credo.Check.Warning.OperationOnSameValues,
         files: %{excluded: ["lib/streaming_graph/persistence/codec/json.ex"]}},
        # Contract suites define their whole shared test suite inside a
        # `using/1` quote (test/support/persistence_store_contract.ex).
        {Credo.Check.Refactor.LongQuoteBlocks,
         files: %{excluded: ["test/support/persistence_store_contract.ex"]}},
        {ExSlop.Check.Readability.NarratorDoc, false},
        {Jump.CredoChecks.AssertReceiveTimeout, min_assert_receive_timeout: 1_000},
        {Jump.CredoChecks.AvoidFunctionLevelElse, []},
        {Jump.CredoChecks.AvoidLoggerConfigureInTest, []},
        {Jump.CredoChecks.ConditionalAssertion, []},
        {Jump.CredoChecks.ForbiddenFunction,
         functions: [
           {:erlang, :term_to_binary,
            "Use NodeId canonical encoding instead (docs/ARCHITECTURE.md section 4.1)."}
         ]},
        {Jump.CredoChecks.NoWordSigilInterpolation, []},
        {Jump.CredoChecks.TestHasNoAssertions, []},
        {Jump.CredoChecks.TooManyAssertions, [max_assertions: 20]},
        {Jump.CredoChecks.TopLevelAliasImportRequire, []},
        # Tooling tests intentionally inspect config files, not application code.
        {Jump.CredoChecks.VacuousTest,
         files: %{
           excluded: [
             "test/hooks/lefthook_test.exs",
             "test/scripts/observability_test.exs",
             "test/scripts/setup_worktree_test.exs"
           ]
         }},
        {Jump.CredoChecks.WeakAssertion, []}
      ]
    }
  ]
}
