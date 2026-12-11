defmodule CrescendoWorker.Config do
  @moduledoc """
  Loads and validates `worker.yml` for macOS, Windows, and Linux worker nodes.
  """

  alias CrescendoCore.Runtime.ProcessControl

  @type t :: %{
          node_id: String.t(),
          master_url: String.t(),
          rpc_url: String.t(),
          artifact_base_url: String.t(),
          tls: %{cacertfile: Path.t(), certfile: Path.t(), keyfile: Path.t()},
          workspace_root: Path.t(),
          slots: pos_integer(),
          priority: integer(),
          capabilities: [String.t()],
          locks: %{optional(String.t()) => pos_integer()},
          providers: map()
        }

  @doc "Loads and resolves a `worker.yml` configuration file."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) when is_binary(path) do
    exp = Path.expand(path)
    base_dir = Path.dirname(exp)

    with {:ok, %{} = raw} <- YamlElixir.read_from_file(exp),
         node_id when is_binary(node_id) and node_id != "" <- raw["node_id"],
         master_url when is_binary(master_url) and master_url != "" <- raw["master_url"],
         %{} = tls_raw <- raw["tls"] do
      tls = %{
        cacertfile: resolve_path(base_dir, tls_raw["cacertfile"] || "ca.pem"),
        certfile: resolve_path(base_dir, tls_raw["certfile"] || "node.pem"),
        keyfile: resolve_path(base_dir, tls_raw["keyfile"] || "node.key")
      }

      os_cap = Atom.to_string(ProcessControl.platform())
      caps = raw["capabilities"] |> List.wrap() |> Enum.map(&to_string/1) |> Kernel.++([os_cap, ProcessControl.arch()]) |> Enum.uniq()
      http_base = ws_to_https_base(master_url)

      {:ok,
       %{
         node_id: node_id,
         master_url: master_url,
         rpc_url: http_base <> "/cluster/rpc",
         artifact_base_url: http_base <> "/cluster/artifacts",
         tls: tls,
         workspace_root: resolve_path(base_dir, raw["workspace_root"] || Path.join(System.tmp_dir!(), "crescendo_workspaces")),
         slots: raw["slots"] || 2,
         priority: raw["priority"] || 50,
         capabilities: caps,
         locks: normalize_locks(raw["locks"] || %{}),
         providers: raw["providers"] || %{}
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_worker_config}
    end
  end

  @doc "Derives the `https://host:port` base URL from a `wss://host:port/cluster/ws` master URL."
  @spec ws_to_https_base(String.t()) :: String.t()
  def ws_to_https_base(url) when is_binary(url) do
    uri = URI.parse(url)
    scheme = if uri.scheme in ["wss", "https"], do: "https", else: "http"
    port = if uri.port, do: ":#{uri.port}", else: ""
    "#{scheme}://#{uri.host}#{port}"
  end

  defp normalize_locks(locks) when is_map(locks) do
    Map.new(locks, fn {k, v} -> {to_string(k), if(is_integer(v) and v > 0, do: v, else: 1)} end)
  end

  defp resolve_path(base_dir, path) when is_binary(path) do
    cond do
      String.starts_with?(path, "~") -> Path.expand(path)
      Path.type(path) == :absolute -> path
      true -> Path.expand(path, base_dir)
    end
  end
end
