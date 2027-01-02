defmodule StreamingGraph.Persistence.Store.Handle do
  @moduledoc """
  The resolved handle onto one running graph's store.

  Carries the adapter module that owns the raw store resource so data calls
  dispatch in the caller without a process hop. Callers resolve one through
  `StreamingGraph.Persistence.Store.fetch_store/1` on each use and never
  cache it.
  """

  alias StreamingGraph.Persistence.Store

  @enforce_keys [:adapter, :store]
  defstruct [:adapter, :store]

  @type t :: %__MODULE__{
          adapter: module(),
          store: Store.store()
        }
end
