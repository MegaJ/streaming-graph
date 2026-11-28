defmodule StreamingGraph.Observability do
  @moduledoc """
  Pure helpers for worktree-scoped observability configuration.

  The shell wrapper in `scripts/observability` calls these helpers so compose
  project names, metrics ports, and rendered Prometheus config cannot drift.
  """

  @type config_values :: %{
          project_name: String.t(),
          metrics_port: pos_integer()
        }

  @doc "Returns a deterministic, compose-safe project name for a worktree root."
  @spec project_name(String.t()) :: String.t()
  def project_name(worktree_root) do
    "sg-obs-" <> digest(worktree_root)
  end

  @doc """
  Returns the host metrics port for a worktree root.

  An explicit override in `1..65_535` wins; otherwise the first four hex digits
  of the worktree digest select a stable port in `25_000..44_999`.
  """
  @spec metrics_port(String.t(), pos_integer() | nil) :: pos_integer()
  def metrics_port(worktree_root, override \\ nil)

  def metrics_port(_worktree_root, override)
      when is_integer(override) and override in 1..65_535 do
    override
  end

  def metrics_port(worktree_root, nil) do
    offset =
      worktree_root
      |> digest()
      |> String.slice(0, 4)
      |> String.to_integer(16)
      |> rem(20_000)

    25_000 + offset
  end

  @doc "Replaces the Prometheus template placeholders with worktree values."
  @spec render_prometheus_config(String.t(), config_values()) :: String.t()
  def render_prometheus_config(template, %{
        project_name: project_name,
        metrics_port: metrics_port
      }) do
    template
    |> String.replace("${PROMEX_PORT:-9568}", Integer.to_string(metrics_port))
    |> String.replace("${COMPOSE_PROJECT_NAME:-sg-obs-local}", project_name)
  end

  defp digest(worktree_root) do
    :crypto.hash(:sha256, worktree_root)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 8)
  end
end
