defmodule CrescendoCore.Workspace do
  @moduledoc """
  Cross-platform isolated workspace manager and OS-aware hook runner for Linux, macOS, and Windows.
  Ensures workspaces always stay strictly inside the configured workspace root.
  """

  alias CrescendoCore.Runtime.ProcessControl

  @doc "Sanitizes a work item key into a filesystem-safe directory name."
  @spec safe_key(String.t()) :: String.t()
  def safe_key(key) when is_binary(key) do
    key
    |> String.trim()
    |> String.replace(~r/[^A-Za-z0-9._-]+/, "_")
    |> String.trim("_")
    |> case do
      "" -> "work"
      sanitized -> sanitized
    end
  end

  @doc "Validates that `candidate` resolves strictly beneath `root`."
  @spec validate_within_root(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def validate_within_root(root, candidate) when is_binary(root) and is_binary(candidate) do
    exp_root = Path.expand(root)
    exp_cand = Path.expand(candidate)

    root_parts = Path.split(exp_root)
    cand_parts = Path.split(exp_cand)

    if length(cand_parts) > length(root_parts) and Enum.take(cand_parts, length(root_parts)) == root_parts do
      {:ok, exp_cand}
    else
      {:error, {:workspace_outside_root, exp_cand, exp_root}}
    end
  end

  @doc "Creates or reuses a workspace directory for `key` under `root`, running optional `after_create` hook if newly created."
  @spec prepare(Path.t(), String.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def prepare(root, key, opts \\ []) when is_binary(root) and is_binary(key) do
    candidate = Path.join(Path.expand(root), safe_key(key))
    hooks = Keyword.get(opts, :hooks, %{})
    env = Keyword.get(opts, :env, %{})
    timeout_ms = Keyword.get(opts, :hook_timeout_ms, 120_000)

    with {:ok, workspace} <- validate_within_root(root, candidate),
         {:ok, created?} <- ensure_dir(workspace) do
      if created? do
        case run_hook(hooks, "after_create", workspace, env: env, timeout_ms: timeout_ms) do
          :ok ->
            {:ok, workspace}

          {:error, _reason} = err ->
            File.rm_rf(workspace)
            err
        end
      else
        {:ok, workspace}
      end
    end
  end

  @doc "Removes a workspace after running optional `before_remove` hook."
  @spec remove(Path.t(), Path.t(), keyword()) :: :ok | {:error, term()}
  def remove(root, workspace, opts \\ []) when is_binary(root) and is_binary(workspace) do
    hooks = Keyword.get(opts, :hooks, %{})
    env = Keyword.get(opts, :env, %{})
    timeout_ms = Keyword.get(opts, :hook_timeout_ms, 60_000)

    with {:ok, validated} <- validate_within_root(root, workspace) do
      if File.dir?(validated) do
        _ = run_hook(hooks, "before_remove", validated, env: env, timeout_ms: timeout_ms)
      end

      case File.rm_rf(validated) do
        {:ok, _} -> :ok
        {:error, reason, path} -> {:error, {:workspace_remove_failed, reason, path}}
      end
    end
  end

  @doc "Resolves and executes a named hook (`after_create`, `before_run`, `after_run`, `before_remove`) with OS-specific override support."
  @spec run_hook(map() | nil, String.t(), Path.t(), keyword()) :: :ok | {:error, term()}
  def run_hook(hooks, hook_name, workspace, opts \\ [])
  def run_hook(nil, _hook_name, _workspace, _opts), do: :ok

  def run_hook(hooks, hook_name, workspace, opts) when is_map(hooks) and is_binary(hook_name) do
    case resolve_hook_script(hooks, hook_name, ProcessControl.platform()) do
      nil ->
        :ok

      "" ->
        :ok

      script when is_binary(script) ->
        env = Map.merge(%{"CRESCENDO_WORKSPACE" => workspace}, Keyword.get(opts, :env, %{}))
        timeout_ms = Keyword.get(opts, :timeout_ms, 120_000)

        case ProcessControl.run_shell(script, cd: workspace, env: env, timeout_ms: timeout_ms) do
          {:ok, {_output, 0}} -> :ok
          {:ok, {output, code}} -> {:error, {:hook_failed, hook_name, code, String.slice(output, 0, 1_000)}}
          {:error, reason} -> {:error, {:hook_error, hook_name, reason}}
        end
    end
  end

  @doc "Selects an OS-specific hook override (`hooks[os][hook_name]`) falling back to generic `hooks[hook_name]`."
  @spec resolve_hook_script(map(), String.t(), ProcessControl.platform()) :: String.t() | nil
  def resolve_hook_script(hooks, hook_name, platform) when is_map(hooks) and is_binary(hook_name) do
    os_key = Atom.to_string(platform)
    os_section = Map.get(hooks, os_key) || Map.get(hooks, platform)

    os_override =
      if is_map(os_section) do
        Map.get(os_section, hook_name) || safe_atom_get(os_section, hook_name)
      end

    os_override || Map.get(hooks, hook_name) || safe_atom_get(hooks, hook_name)
  end

  defp ensure_dir(path) do
    cond do
      File.dir?(path) ->
        {:ok, false}

      File.exists?(path) ->
        File.rm_rf!(path)
        File.mkdir_p!(path)
        {:ok, true}

      true ->
        File.mkdir_p!(path)
        {:ok, true}
    end
  rescue
    e -> {:error, {:workspace_mkdir_failed, Exception.message(e)}}
  end

  defp safe_atom_get(map, key) when is_binary(key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end
end
