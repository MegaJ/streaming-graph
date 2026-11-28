import Config

# PromEx exposes /metrics through its standalone Cowboy server. The port is
# environment-driven so each worktree can run its own BEAM app without clashing.
config :streaming_graph, StreamingGraph.PromEx,
  disabled: false,
  manual_metrics_start_delay: :no_delay,
  drop_metrics_groups: [],
  grafana: :disabled,
  metrics_server: [
    port: String.to_integer(System.get_env("PROMEX_PORT") || "9568"),
    path: "/metrics"
  ]

import_config "#{config_env()}.exs"
