import Config

# Tests never bind a metrics port or start Grafana upload tasks.
config :streaming_graph, StreamingGraph.PromEx, disabled: true
