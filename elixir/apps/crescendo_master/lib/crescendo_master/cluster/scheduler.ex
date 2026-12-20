defmodule CrescendoMaster.Cluster.Scheduler do
  @moduledoc """
  Topology-aware node selector matching work items to Linux, macOS, and Windows nodes:

  1. Filters online, non-draining nodes matching required `platform`, `capabilities`,
     available `provider` CLI, free slot capacity, required hardware `locks`, and per-node Quiet Window.
  2. For OS/capability-pinned tasks: picks the least-loaded matching node (or waits gracefully).
  3. For `platform: "any"` tasks (**General Compute Pooling**): ranks by `priority` DESC
     (preferring Linux Master for fast local I/O) and seamlessly overflows to idle Mac/Windows slots!
  """

  alias CrescendoMaster.Cluster.NodeRegistry
  alias CrescendoMaster.QuietWindow

  @doc "Selects the best eligible node for a workstream requirement."
  @spec select_node(keyword(), GenServer.server()) :: {:ok, NodeRegistry.node_info()} | {:wait, String.t()}
  def select_node(requirements, registry \\ NodeRegistry) do
    nodes = NodeRegistry.list_nodes(registry)
    select_from_nodes(nodes, requirements)
  end

  @doc "Pure node selection over a snapshot list of nodes (easy to test deterministically)."
  @spec select_from_nodes([NodeRegistry.node_info()], keyword()) :: {:ok, NodeRegistry.node_info()} | {:wait, String.t()}
  def select_from_nodes(nodes, requirements) when is_list(nodes) do
    platform = to_string(Keyword.get(requirements, :platform, "any"))
    capabilities = List.wrap(Keyword.get(requirements, :capabilities, []))
    provider = Keyword.get(requirements, :provider)
    locks = List.wrap(Keyword.get(requirements, :locks, []))
    quiet_task? = Keyword.get(requirements, :quiet_task, false)
    quiet_windows = Keyword.get(requirements, :quiet_windows, %{})
    now = Keyword.get(requirements, :now, DateTime.utc_now())

    matching_topology =
      Enum.filter(nodes, fn node ->
        matches_platform?(node, platform) and
          matches_capabilities?(node, capabilities) and
          matches_provider?(node, provider)
      end)

    available =
      Enum.filter(matching_topology, fn node ->
        node.status == :online and
          Map.get(node, :disk_pressure, :ok) != :hard and
          MapSet.size(node.active_leases) < node.slots and
          locks_free?(node, locks) and
          quiet_admitted?(node, quiet_task?, Map.get(quiet_windows, node.node_id), now)
      end)

    case {matching_topology, available} do
      {[], _} ->
        {:wait, "no cluster node matches platform=#{platform} capabilities=#{inspect(capabilities)} provider=#{inspect(provider)}"}

      {_, []} ->
        if Enum.any?(matching_topology, &(Map.get(&1, :disk_pressure, :ok) == :hard)) do
          {:wait, "matching #{platform} node(s) paused due to hard disk watermark"}
        else
          {:wait, "matching #{platform} node(s) currently busy, offline, draining, or in quiet window"}
        end

      {_, candidates} ->
        chosen =
          if platform == "any" do
            # General compute pooling: prefer higher priority when free, overflow cleanly when primary is saturated.
            Enum.min_by(candidates, fn n ->
              load_ratio = MapSet.size(n.active_leases) / max(n.slots, 1)
              {-n.priority, load_ratio, n.node_id}
            end)
          else
            # Pinned OS/capability: pick least-loaded matching node.
            Enum.min_by(candidates, fn n ->
              load_ratio = MapSet.size(n.active_leases) / max(n.slots, 1)
              {load_ratio, -n.priority, n.node_id}
            end)
          end

        {:ok, chosen}
    end
  end

  defp matches_platform?(_node, "any"), do: true
  defp matches_platform?(node, platform), do: String.downcase(node.os) == String.downcase(platform)

  defp matches_capabilities?(node, required) do
    node_caps = node.capabilities |> Enum.map(&String.downcase(to_string(&1))) |> MapSet.new()
    Enum.all?(required, &MapSet.member?(node_caps, String.downcase(to_string(&1))))
  end

  defp matches_provider?(_node, nil), do: true

  defp matches_provider?(node, provider) do
    key = to_string(provider)

    case Map.get(node.providers, key) do
      %{"available" => false} -> false
      %{available: false} -> false
      _ -> true
    end
  end

  defp locks_free?(node, required_locks) do
    Enum.all?(required_locks, fn lock_name ->
      cap = Map.get(node.locks, lock_name, 1)
      held = node.held_locks |> Map.get(lock_name, MapSet.new()) |> MapSet.size()
      held < cap
    end)
  end

  defp quiet_admitted?(_node, _quiet_task?, nil, _now), do: true

  defp quiet_admitted?(_node, quiet_task?, window_cfg, now) do
    case QuietWindow.observe(window_cfg, now).phase do
      :idle -> not quiet_task?
      :preparing -> false
      :active -> quiet_task?
    end
  end
end
