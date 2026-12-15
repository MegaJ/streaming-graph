defmodule StreamingGraph.Testing.SyntheticAptData do
  @moduledoc """
  Builds a synthetic APT-shaped graph for the default acceptance test.

  The data is local and deterministic in shape: mostly benign endpoint noise plus
  one planted exfiltration sequence. The caller supplies a run id so node ids do
  not collide with other tests.

  The returned operation list is a deterministic/canonical fixture description.
  Delivery order/shuffle is owned by the caller/test (for example the acceptance
  test uses `Enum.shuffle/1`), so ExUnit's seed makes shuffled order reproducible.
  """

  alias StreamingGraph.NodeId

  @event_edge_type "EVENT"

  @type node_id :: binary()
  @type operation :: {node_id(), term()}

  @doc "Returns the planted file node id for `run_id`."
  @spec planted_file_id(term()) :: node_id()
  def planted_file_id(run_id), do: node_id(run_id, "planted_file")

  @doc """
  Returns write operations that create benign noise and one planted exfiltration chain.

  The planted chain is: WRITE to file, READ of file, DELETE of file by process,
  and SEND by that same process. Benign noise includes near-misses that fail one
  required part of the pattern.
  """
  @spec operations(term()) :: list(operation())
  def operations(run_id) do
    planted_operations(run_id) ++ benign_operations(run_id)
  end

  # Builds the one true exfiltration sequence.
  defp planted_operations(run_id) do
    ids = planted_ids(run_id)

    []
    |> add_event(%{subject_id: ids.file, event_id: ids.write_event, event_type: "WRITE"})
    |> add_event(%{subject_id: ids.file, event_id: ids.read_event, event_type: "READ"})
    |> add_event(%{subject_id: ids.file, event_id: ids.delete_event, event_type: "DELETE"})
    |> connect(ids.process, ids.delete_event)
    |> add_property(ids.send_event, %{property_key: "type", value: "SEND"})
    |> connect(ids.process, ids.send_event)
    |> add_property(ids.file, %{property_key: "path", value: "/secrets/plans.txt"})
    |> add_property(ids.process, %{property_key: "pid", value: 4242})
  end

  # Returns node ids for the planted exfiltration sequence.
  defp planted_ids(run_id) do
    %{
      file: planted_file_id(run_id),
      write_event: node_id(run_id, "planted_write_event"),
      read_event: node_id(run_id, "planted_read_event"),
      delete_event: node_id(run_id, "planted_delete_event"),
      process: node_id(run_id, "planted_process"),
      send_event: node_id(run_id, "planted_send_event")
    }
  end

  # Builds benign look-alikes that should not match.
  defp benign_operations(run_id) do
    []
    |> benign_no_delete(run_id)
    |> benign_no_send(run_id)
    |> benign_wrong_sender(run_id)
    |> benign_wrong_event_type(run_id)
  end

  # Benign file: written and read but never deleted.
  defp benign_no_delete(operations, run_id) do
    file = node_id(run_id, "benign_no_delete_file")

    operations
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_no_delete_write"),
      event_type: "WRITE"
    })
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_no_delete_read"),
      event_type: "READ"
    })
    |> add_property(file, %{property_key: "path", value: "/tmp/benign-no-delete.txt"})
  end

  # Benign file: deleted by a process that never sends.
  defp benign_no_send(operations, run_id) do
    file = node_id(run_id, "benign_no_send_file")
    process = node_id(run_id, "benign_no_send_process")
    delete_event = node_id(run_id, "benign_no_send_delete")

    operations
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_no_send_write"),
      event_type: "WRITE"
    })
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_no_send_read"),
      event_type: "READ"
    })
    |> add_event(%{subject_id: file, event_id: delete_event, event_type: "DELETE"})
    |> connect(process, delete_event)
    |> add_property(file, %{property_key: "path", value: "/tmp/benign-no-send.txt"})
    |> add_property(process, %{property_key: "pid", value: 1001})
  end

  # Benign file: one process deletes, a different process sends.
  defp benign_wrong_sender(operations, run_id) do
    file = node_id(run_id, "benign_wrong_sender_file")
    delete_event = node_id(run_id, "benign_wrong_sender_delete")
    deleting_process = node_id(run_id, "benign_wrong_sender_deleter")
    sending_process = node_id(run_id, "benign_wrong_sender_sender")

    operations
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_wrong_sender_write"),
      event_type: "WRITE"
    })
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_wrong_sender_read"),
      event_type: "READ"
    })
    |> add_event(%{subject_id: file, event_id: delete_event, event_type: "DELETE"})
    |> connect(deleting_process, delete_event)
    |> add_event(%{
      subject_id: sending_process,
      event_id: node_id(run_id, "benign_wrong_sender_send"),
      event_type: "SEND"
    })
    |> add_property(file, %{property_key: "path", value: "/tmp/benign-wrong-sender.txt"})
  end

  # Benign file: deleting process emits RECEIVE, not SEND.
  defp benign_wrong_event_type(operations, run_id) do
    file = node_id(run_id, "benign_wrong_type_file")
    delete_event = node_id(run_id, "benign_wrong_type_delete")
    process = node_id(run_id, "benign_wrong_type_process")

    operations
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_wrong_type_write"),
      event_type: "WRITE"
    })
    |> add_event(%{
      subject_id: file,
      event_id: node_id(run_id, "benign_wrong_type_read"),
      event_type: "READ"
    })
    |> add_event(%{subject_id: file, event_id: delete_event, event_type: "DELETE"})
    |> connect(process, delete_event)
    |> add_event(%{
      subject_id: process,
      event_id: node_id(run_id, "benign_wrong_type_receive"),
      event_type: "RECEIVE"
    })
    |> add_property(file, %{property_key: "path", value: "/tmp/benign-wrong-type.txt"})
  end

  # Adds an event node of `event_type` connected to `subject` by an EVENT edge.
  defp add_event(operations, %{subject_id: subject_id, event_id: event_id, event_type: event_type}) do
    operations
    |> add_property(event_id, %{property_key: "type", value: event_type})
    |> connect(event_id, subject_id)
  end

  # Adds one node property write.
  defp add_property(operations, node_id, %{property_key: property_key, value: value}) do
    prepend_operation(operations, node_id, {:set_property, property_key, value})
  end

  # Prepends one node-addressed write operation.
  defp prepend_operation(operations, node_id, operation), do: [{node_id, operation} | operations]

  # Adds reciprocal EVENT half-edges between source and target.
  defp connect(operations, source_id, target_id) do
    [
      {source_id, {:add_half_edge, {:outgoing, @event_edge_type, target_id}}},
      {target_id, {:add_half_edge, {:incoming, @event_edge_type, source_id}}}
      | operations
    ]
  end

  # Builds a deterministic node id for a synthetic record name.
  defp node_id(run_id, name), do: NodeId.from_values(["synthetic-apt", run_id, name])
end
