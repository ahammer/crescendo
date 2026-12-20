defmodule CrescendoMaster.MCPServer do
  @moduledoc """
  Primary MCP/Chat operator interface for Crescendo v2.

  Served both locally over stdio on Linux (`crescendo mcp crescendo.yml`) AND
  remotely over mTLS `/cluster/rpc` for macOS/Windows chat sessions (`crescendo-worker mcp worker.yml`).
  Worker agent sessions (`CRESCENDO_WORK_ITEM` set) are blocked from calling operator mutations.
  """

  alias CrescendoCore.MCP.JsonRpc
  alias CrescendoMaster.{AutopilotRunner, Board, Council, DiskHygiene, Governor, QuotaProbe, ReportCardRunner}
  alias CrescendoMaster.Cluster.{LeaseManager, NodeRegistry}
  alias CrescendoMaster.Routing.PolicyState
  alias CrescendoMasterWeb.Transcript

  @doc "Runs a local stdio MCP server loop against `state_root`."
  @spec run_stdio(Path.t(), keyword()) :: :ok | {:error, term()}
  def run_stdio(state_root, opts \\ []) when is_binary(state_root) do
    input = Keyword.get(opts, :input, :stdio)
    output = Keyword.get(opts, :output, :stdio)
    operator? = System.get_env("CRESCENDO_WORK_ITEM") in [nil, ""]

    init_state = %{
      initialized: false,
      operator: Keyword.get(opts, :operator, operator?),
      state_root: state_root,
      peer_cn: "local-linux"
    }

    JsonRpc.stdio_loop(input, output, init_state, &handle/2)
  end

  @doc "Handles a single decoded MCP JSON-RPC 2.0 request."
  @spec handle(map(), map()) :: {map() | nil, map()}
  def handle(%{"jsonrpc" => "2.0", "method" => "initialize", "id" => id} = msg, state) do
    version = JsonRpc.negotiate_version(get_in(msg, ["params", "protocolVersion"]))

    reply =
      JsonRpc.result(id, %{
        "protocolVersion" => version,
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => "crescendo-v2", "version" => "2.0.0"}
      })

    {reply, %{state | initialized: true}}
  end

  def handle(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}, state), do: {nil, state}
  def handle(%{"jsonrpc" => "2.0", "method" => "ping", "id" => id}, state), do: {JsonRpc.result(id, %{}), state}

  def handle(%{"jsonrpc" => "2.0", "id" => id}, %{initialized: false} = state) do
    {JsonRpc.error(id, -32_002, "initialize first"), state}
  end

  def handle(%{"jsonrpc" => "2.0", "method" => "tools/list", "id" => id}, state) do
    {JsonRpc.result(id, %{"tools" => tool_specs()}), state}
  end

  def handle(%{"jsonrpc" => "2.0", "method" => "tools/call", "id" => id, "params" => %{"name" => name} = params}, state) do
    args = Map.get(params, "arguments", %{}) || %{}

    reply =
      case call_tool(name, args, state) do
        {:ok, data} -> JsonRpc.tool_ok(id, data)
        {:error, reason} when is_binary(reason) -> JsonRpc.tool_error(id, reason)
        {:error, reason} -> JsonRpc.tool_error(id, inspect(reason))
      end

    {reply, state}
  end

  def handle(%{"jsonrpc" => "2.0", "id" => id}, state), do: {JsonRpc.error(id, -32_601, "method not found"), state}
  def handle(%{"jsonrpc" => "2.0", "method" => _}, state), do: {nil, state}
  def handle(_, state), do: {JsonRpc.error(nil, -32_600, "invalid request"), state}

  @doc "Returns the complete list of MCP tool schemas."
  @spec list_tools() :: [map()]
  def list_tools, do: tool_specs()

  @doc "Returns the complete list of MCP tool schemas."
  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      tool(
        "crescendo_work_create",
        "Create a native work item (defaults to ready for operator).",
        false,
        %{
          "project_id" => %{"type" => "string"},
          "title" => %{"type" => "string"},
          "description" => %{"type" => "string"},
          "acceptance_criteria" => %{"type" => "string"},
          "platform" => %{"type" => "string", "enum" => ~w(any linux macos windows)},
          "required_capabilities" => %{"type" => "array", "items" => %{"type" => "string"}},
          "complexity" => %{"type" => "string", "enum" => ~w(routine standard complex exceptional)},
          "risk" => %{"type" => "string", "enum" => ~w(low normal high)},
          "depends_on" => %{"type" => "array", "items" => %{"type" => "string"}},
          "state" => %{"type" => "string", "enum" => ~w(inbox ready)}
        },
        ["project_id", "title"]
      ),
      tool(
        "crescendo_work_list",
        "List or search native work items and inbox proposals.",
        true,
        %{
          "project_id" => %{"type" => "string"},
          "state" => %{"type" => "string"},
          "platform" => %{"type" => "string"},
          "search" => %{"type" => "string"},
          "limit" => %{"type" => "integer"}
        },
        []
      ),
      tool(
        "crescendo_work_get",
        "Inspect a work item with scorecards, runs, OS matrix, reviews, and council ballots.",
        true,
        %{
          "key" => %{"type" => "string"}
        },
        ["key"]
      ),
      tool(
        "crescendo_work_transcript",
        "Read bounded recent JSONL transcript events and latest run metadata for a work item.",
        true,
        %{
          "key" => %{"type" => "string"},
          "limit" => %{"type" => "integer"}
        },
        ["key"]
      ),
      tool(
        "crescendo_work_update",
        "Update a work item's state, priority, platform, or capabilities.",
        false,
        %{
          "key" => %{"type" => "string"},
          "state" => %{"type" => "string"},
          "priority_score" => %{"type" => "number"},
          "platform" => %{"type" => "string"},
          "required_capabilities" => %{"type" => "array", "items" => %{"type" => "string"}}
        },
        ["key"]
      ),
      tool(
        "crescendo_inbox_approve",
        "Approve a ranked inbox proposal and promote it to ready.",
        false,
        %{"key" => %{"type" => "string"}},
        ["key"]
      ),
      tool(
        "crescendo_inbox_reject",
        "Reject/retire an inbox or queued work item.",
        false,
        %{
          "key" => %{"type" => "string"},
          "reason" => %{"type" => "string"}
        },
        ["key"]
      ),
      tool(
        "crescendo_scorecard_summary",
        "Read cycle scorecard, throughput, provider spend, review, and OS matrix summary.",
        true,
        %{
          "hours" => %{"type" => "integer"}
        },
        []
      ),
      tool(
        "crescendo_council_ask",
        "Convene the 3-model Council (AGY + Claude + Codex -> AGY Chair) on any question or RFC.",
        false,
        %{
          "prompt" => %{"type" => "string"},
          "topic" => %{"type" => "string"},
          "project_id" => %{"type" => "string"}
        },
        ["prompt"]
      ),
      tool("crescendo_cluster_status", "Read live status of Linux/macOS/Windows nodes, slots, leases, and Governor state.", true, %{}, []),
      tool(
        "crescendo_node_drain",
        "Drain a specific worker node so no new work is leased to it.",
        false,
        %{"node_id" => %{"type" => "string"}},
        ["node_id"]
      ),
      tool("crescendo_node_undrain", "Resume scheduling on a drained worker node.", false, %{"node_id" => %{"type" => "string"}}, [
        "node_id"
      ]),
      tool("crescendo_quota_status", "Read live 4-pool quota status (agy:gemini, agy:3p, claude, codex) and weekly pacing.", true, %{}, []),
      tool("crescendo_gain_get", "Read global intelligence gain (0..2).", true, %{}, []),
      tool("crescendo_gain_set", "Set global intelligence gain (0..2).", false, %{"gain" => %{"type" => "number"}}, ["gain"]),
      tool(
        "crescendo_frontier_mode_get",
        "Read work-execution Frontier/Boost permission (disabled by default; Report Cards and code reviews keep Frontier enabled independently).",
        true,
        %{},
        []
      ),
      tool(
        "crescendo_frontier_mode_set",
        "Enable or disable Frontier/Boost permission (tier_3 models; optional ISO-8601 expires_at).",
        false,
        %{
          "enabled" => %{"type" => "boolean"},
          "expires_at" => %{"type" => "string"}
        },
        ["enabled"]
      ),
      tool(
        "crescendo_drain_set",
        "Enable or disable global cluster dispatch drain.",
        false,
        %{
          "draining" => %{"type" => "boolean"},
          "reason" => %{"type" => "string"}
        },
        ["draining"]
      ),
      tool(
        "crescendo_autopilot_run",
        "Trigger an immediate v2 Autopilot research & scorecard scan for an enabled project.",
        false,
        %{"project_id" => %{"type" => "string"}},
        ["project_id"]
      ),
      tool(
        "crescendo_cycle_status",
        "Read active and recent Report Card cycles, metrics, and latest pillar ratings for a project.",
        true,
        %{"project_id" => %{"type" => "string"}, "limit" => %{"type" => "integer"}},
        []
      ),
      tool(
        "crescendo_report_card_run",
        "Trigger an immediate live Report Card probe + assessment cycle for an enabled project.",
        false,
        %{"project_id" => %{"type" => "string"}},
        ["project_id"]
      ),
      tool(
        "crescendo_disk_status",
        "Read Master and per-node disk usage, managed directory sizes, 48h retention state, and watermark pressure.",
        true,
        %{},
        []
      ),
      tool(
        "crescendo_disk_cleanup",
        "Trigger an immediate disk-space hygiene sweep (mode: normal | aggressive | cycle).",
        false,
        %{"mode" => %{"type" => "string", "enum" => ~w(normal aggressive cycle)}},
        []
      )
    ]
  end

  defp call_tool("crescendo_work_list", args, _state) do
    items =
      Board.list_work_items(
        project_id: args["project_id"],
        state: args["state"],
        platform: args["platform"],
        search: args["search"],
        limit: args["limit"] || 50
      )

    {:ok, %{count: length(items), items: Enum.map(items, &serialize_item/1)}}
  end

  defp call_tool("crescendo_work_get", %{"key" => key}, _state) do
    case Board.get_work_item(key, preload: true) do
      nil -> {:error, "work item #{key} not found"}
      item -> {:ok, serialize_item_detail(item)}
    end
  end

  defp call_tool("crescendo_work_transcript", %{"key" => key} = args, _state) do
    case Board.get_work_item(key, preload: true) do
      nil ->
        {:error, "work item not found"}

      item ->
        limit = normalize_transcript_limit(args["limit"])
        snap = Transcript.latest_for_item(item, limit)

        {:ok,
         %{
           work_item: item.key,
           run_uid: snap.run_uid,
           status: snap.status,
           provider: snap.provider,
           model: snap.model,
           events: snap.events
         }}
    end
  end

  defp call_tool("crescendo_scorecard_summary", args, _state) do
    {:ok, Board.cycle_summary(hours: args["hours"] || 24)}
  end

  defp call_tool("crescendo_cluster_status", _args, _state) do
    nodes = safe_call(fn -> NodeRegistry.list_nodes() end, [])
    leases = safe_call(fn -> LeaseManager.list_leases() end, [])
    gov = safe_call(fn -> Governor.snapshot() end, %{})
    hygiene = safe_call(fn -> DiskHygiene.status() end, %{})

    {:ok,
     %{
       nodes: Enum.map(nodes, &serialize_node/1),
       active_leases: length(leases),
       governor: gov,
       disk_hygiene: hygiene
     }}
  end

  defp call_tool("crescendo_disk_status", _args, _state) do
    nodes = safe_call(fn -> NodeRegistry.list_nodes() end, [])
    hygiene = safe_call(fn -> DiskHygiene.status() end, %{})

    {:ok,
     Map.put(
       hygiene,
       :nodes,
       Enum.map(
         nodes,
         &%{
           node_id: &1.node_id,
           os: &1.os,
           status: Atom.to_string(&1.status),
           disk: &1.disk,
           disk_pressure: Atom.to_string(&1.disk_pressure)
         }
       )
     )}
  end

  defp call_tool("crescendo_quota_status", _args, _state) do
    {:ok, safe_call(fn -> QuotaProbe.status() end, %{pool_states: %{}, snapshots: %{}})}
  end

  defp call_tool("crescendo_gain_get", _args, state) do
    {:ok, PolicyState.gain_status(state_root(state))}
  end

  defp call_tool("crescendo_frontier_mode_get", _args, state) do
    {:ok, PolicyState.frontier_status(state_root(state))}
  end

  defp call_tool("crescendo_cycle_status", args, _state) do
    opts =
      [limit: args["limit"] || 10]
      |> then(fn o -> if is_binary(args["project_id"]), do: Keyword.put(o, :project_id, args["project_id"]), else: o end)

    cycles =
      Board.list_cycles(opts)
      |> Enum.map(fn c ->
        rc = if Ecto.assoc_loaded?(c.report_card), do: c.report_card, else: nil

        %{
          cycle_number: c.cycle_number,
          project_id: c.project_id,
          state: c.state,
          deadline_at: c.deadline_at,
          closed_at: c.closed_at,
          close_reason: c.close_reason,
          metrics: c.metrics,
          report_card:
            if(rc,
              do: %{
                source_sha: rc.source_sha,
                published_sha: rc.published_sha,
                summary: rc.summary,
                ratings: rc.ratings,
                evidence_dir: rc.evidence_dir
              }
            )
        }
      end)

    {:ok, %{cycles: cycles}}
  end

  defp call_tool(_name, _args, %{operator: false}), do: {:error, "operator session required for mutations"}

  defp call_tool("crescendo_report_card_run", %{"project_id" => project_id}, state) do
    case Board.get_project(project_id) do
      nil ->
        {:error, "project #{project_id} not found"}

      project ->
        with {:ok, res} <- ReportCardRunner.run_cycle_report_card(project, state_root: state_root(state)) do
          {:ok,
           %{
             cycle_number: res.cycle.cycle_number,
             state: res.cycle.state,
             created: Enum.map(res.created, &%{key: &1.key, category: &1.category, title: &1.title, score: &1.priority_score}),
             skipped: res.skipped,
             published_sha: res.published_sha
           }}
        end
    end
  end

  defp call_tool("crescendo_autopilot_run", %{"project_id" => project_id}, state) do
    case Board.get_project(project_id) do
      nil -> {:error, "project #{project_id} not found"}
      project -> AutopilotRunner.run_for_project(project, state_root: state_root(state))
    end
  end

  defp call_tool("crescendo_work_create", args, _state) do
    with {:ok, item} <- Board.create_work_item(Map.put_new(args, "source", "operator")) do
      {:ok, serialize_item(item)}
    end
  end

  defp call_tool("crescendo_work_update", %{"key" => key} = args, _state) do
    case Board.get_work_item(key) do
      nil ->
        {:error, "work item #{key} not found"}

      item ->
        with {:ok, updated} <- Board.update_work_item(item, Map.delete(args, "key")) do
          {:ok, serialize_item(updated)}
        end
    end
  end

  defp call_tool("crescendo_inbox_approve", %{"key" => key}, _state) do
    case Board.get_work_item(key) do
      nil -> {:error, "work item #{key} not found"}
      item -> with {:ok, updated} <- Board.approve_inbox_item(item), do: {:ok, serialize_item(updated)}
    end
  end

  defp call_tool("crescendo_inbox_reject", %{"key" => key} = args, _state) do
    case Board.get_work_item(key) do
      nil ->
        {:error, "work item #{key} not found"}

      item ->
        with {:ok, updated} <- Board.reject_inbox_item(item, args["reason"] || "rejected_by_operator"), do: {:ok, serialize_item(updated)}
    end
  end

  defp call_tool("crescendo_council_ask", %{"prompt" => prompt} = args, _state) do
    Council.convene(prompt,
      topic: args["topic"] || "architecture",
      project_id: args["project_id"],
      trigger_reason: "operator_mcp"
    )
  end

  defp call_tool("crescendo_node_drain", %{"node_id" => node_id}, _state) do
    case safe_call(fn -> NodeRegistry.set_drain(node_id, true) end, {:error, :cluster_offline}) do
      {:ok, node} -> {:ok, serialize_node(node)}
      error -> error
    end
  end

  defp call_tool("crescendo_node_undrain", %{"node_id" => node_id}, _state) do
    case safe_call(fn -> NodeRegistry.set_drain(node_id, false) end, {:error, :cluster_offline}) do
      {:ok, node} -> {:ok, serialize_node(node)}
      error -> error
    end
  end

  defp call_tool("crescendo_gain_set", %{"gain" => gain}, state) do
    PolicyState.set_gain(state_root(state), gain)
  end

  defp call_tool("crescendo_frontier_mode_set", %{"enabled" => enabled} = args, state) do
    PolicyState.set_frontier(state_root(state), enabled, args["expires_at"])
  end

  defp call_tool("crescendo_drain_set", %{"draining" => draining} = args, _state) do
    case safe_call(fn -> Governor.set_drain(draining, args["reason"]) end, {:error, :governor_offline}) do
      :ok -> {:ok, %{draining: draining, reason: args["reason"]}}
      error -> error
    end
  end

  defp call_tool("crescendo_disk_cleanup", args, _state) do
    DiskHygiene.run_sweep(mode: args["mode"] || "normal")
  end

  defp call_tool(unknown, _args, _state), do: {:error, "unknown tool or invalid arguments: #{unknown}"}

  defp state_root(state), do: Map.get(state, :state_root) || Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())

  defp normalize_transcript_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, 200)
  defp normalize_transcript_limit(_limit), do: 50

  defp safe_call(fun, fallback) do
    fun.()
  catch
    :exit, _ -> fallback
  end

  defp serialize_item(i) do
    %{
      key: i.key,
      project_id: i.project_id,
      state: i.state,
      source: i.source,
      title: i.title,
      platform: i.platform,
      required_capabilities: i.required_capabilities,
      complexity: i.complexity,
      risk: i.risk,
      priority_score: i.priority_score,
      attempt_count: i.attempt_count,
      pr_url: i.pr_url,
      author_provider: i.author_provider,
      author_model: i.author_model
    }
  end

  defp serialize_item_detail(i) do
    serialize_item(i)
    |> Map.merge(%{
      description: i.description,
      acceptance_criteria: i.acceptance_criteria,
      workpad: i.workpad,
      scorecards: Enum.map(i.scorecards || [], &%{origin: &1.origin, composite_score: &1.composite_score, rationale: &1.rationale}),
      runs:
        Enum.map(
          i.runs || [],
          &%{run_uid: &1.run_uid, node_id: &1.node_id, node_os: &1.node_os, provider: &1.provider, model: &1.model, status: &1.status}
        ),
      reviews:
        Enum.map(i.reviews || [], &%{provider: &1.provider, model: &1.model, family: &1.family, verdict: &1.verdict, summary: &1.summary}),
      matrices:
        Enum.map(i.verification_matrices || [], fn m ->
          %{
            pr_head_sha: m.pr_head_sha,
            status: m.status,
            results: Enum.map(m.results || [], &%{platform: &1.platform, node_id: &1.node_id, status: &1.status, summary: &1.summary})
          }
        end)
    })
  end

  defp serialize_node(n) do
    %{
      node_id: n.node_id,
      os: n.os,
      arch: n.arch,
      transport: Atom.to_string(n.transport),
      status: Atom.to_string(n.status),
      slots: n.slots,
      busy_slots: MapSet.size(n.active_leases),
      priority: n.priority,
      capabilities: n.capabilities,
      providers: n.providers,
      disk: n.disk,
      disk_pressure: Atom.to_string(Map.get(n, :disk_pressure, :ok))
    }
  end

  defp tool(name, desc, readonly?, props, required) do
    %{
      "name" => name,
      "description" => desc,
      "inputSchema" => %{
        "type" => "object",
        "properties" => props,
        "required" => required,
        "additionalProperties" => false
      },
      "annotations" => %{"readOnlyHint" => readonly?}
    }
  end
end
