import Config

config :streaming_graph, StreamingGraph.Cypher.Parser.DecypherPort,
  executable_path: Path.expand("../tools/cypher_ast_port/target/debug/cypher_ast_port", __DIR__)
