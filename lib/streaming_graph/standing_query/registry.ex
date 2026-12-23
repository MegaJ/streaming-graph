defmodule StreamingGraph.StandingQuery.Registry do
  @moduledoc """
  ETS-backed registry of compiled standing queries.

  Nodes read this table to learn which standing queries exist. The
  StandingQueryManager owns writes; nodes treat the table as read-only.
  """

  use GenServer

  alias StreamingGraph.Graphs
  alias StreamingGraph.StandingQuery

  @table_name __MODULE__

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options \\ []) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @impl GenServer
  def init(_options) do
    table_name =
      :ets.new(@table_name, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    :ok =
      Graphs.register_component(
        StreamingGraph.default_graph_id(),
        :standing_query_registry,
        table_name
      )

    {:ok, %{table_name: table_name}}
  end

  @spec put(StandingQuery.t()) :: :ok
  def put(%StandingQuery{standing_query_id: standing_query_id} = standing_query)
      when is_binary(standing_query_id) do
    true = :ets.insert(@table_name, {standing_query_id, standing_query})
    :ok
  end

  @spec get(StandingQuery.standing_query_id()) :: {:ok, StandingQuery.t()} | :error
  def get(standing_query_id) when is_binary(standing_query_id) do
    case :ets.lookup(@table_name, standing_query_id) do
      [{^standing_query_id, standing_query}] -> {:ok, standing_query}
      [] -> :error
    end
  end

  @spec all() :: [StandingQuery.t()]
  def all do
    @table_name
    |> :ets.tab2list()
    |> Enum.map(fn {_standing_query_id, standing_query} -> standing_query end)
    |> Enum.sort_by(& &1.standing_query_id)
  end

  @doc "Clears all registered standing queries. Intended for tests."
  @spec clear() :: :ok
  def clear do
    true = :ets.delete_all_objects(@table_name)
    :ok
  end
end
