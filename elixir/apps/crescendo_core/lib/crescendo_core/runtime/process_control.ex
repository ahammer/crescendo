defmodule CrescendoCore.Runtime.ProcessControl do
  @moduledoc """
  Cross-platform subprocess launcher and process-tree terminator for Linux, macOS, and Windows.
  Replaces Linux-only `/proc` and raw `kill -KILL -- -pid` assumptions.
  """

  @type platform :: :linux | :macos | :windows | :unknown

  @doc "Returns the current OS platform atom."
  @spec platform() :: platform()
  def platform do
    case :os.type() do
      {:unix, :linux} -> :linux
      {:unix, :darwin} -> :macos
      {:win32, _} -> :windows
      _ -> :unknown
    end
  end

  @doc "Returns the current CPU architecture normalized to `x86_64` or `arm64`."
  @spec arch() :: String.t()
  def arch do
    raw = :erlang.system_info(:system_architecture) |> to_string() |> String.downcase()

    cond do
      String.contains?(raw, "aarch64") or String.contains?(raw, "arm64") -> "arm64"
      String.contains?(raw, "x86_64") or String.contains?(raw, "amd64") or String.contains?(raw, "win64") -> "x86_64"
      true -> raw
    end
  end

  @doc "Opens a streaming line-oriented port for an executable with cross-platform process protection."
  @spec open_port(String.t(), [String.t()], keyword()) :: {:ok, port()} | {:error, term()}
  def open_port(executable, args, opts \\ []) when is_binary(executable) and is_list(args) do
    case resolve_executable(executable) do
      nil ->
        {:error, {:executable_not_found, executable}}

      exe_path ->
        {spawn_exe, spawn_args} = maybe_wrap_null_stdin(exe_path, args, opts)
        port_opts = build_port_opts(spawn_args, opts)
        port = Port.open({:spawn_executable, String.to_charlist(spawn_exe)}, port_opts)
        protect(port)
        {:ok, port}
    end
  rescue
    error -> {:error, {:port_open_failed, Exception.message(error)}}
  end

  defp maybe_wrap_null_stdin(exe_path, args, opts) do
    if Keyword.get(opts, :stdin) == :null and platform() != :windows and File.regular?("/bin/sh") do
      {"/bin/sh", ["-c", ~s(exec "$@" </dev/null), "_", exe_path | args]}
    else
      {exe_path, args}
    end
  end

  @doc "Runs a command to completion with a timeout and optional output bounds (`:output_limit`, `:retain_tail_bytes`, `:retain_head_bytes`), cleaning up the whole tree on exit/timeout."
  @spec run(String.t(), [String.t()], keyword()) ::
          {:ok, {String.t(), non_neg_integer()}} | {:error, term()}
  def run(executable, args, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)
    output_mode = parse_output_mode(opts)

    with {:ok, port} <- open_port(executable, args, Keyword.merge([line: false, stderr_to_stdout: true], opts)) do
      try do
        collect(port, "", System.monotonic_time(:millisecond) + timeout_ms, output_mode)
      after
        stop(port)
      end
    end
  end

  @doc "Runs a shell snippet using the host's native shell (`sh`/`bash` on POSIX, `pwsh`/`powershell` on Windows)."
  @spec run_shell(String.t(), keyword()) :: {:ok, {String.t(), non_neg_integer()}} | {:error, term()}
  def run_shell(script, opts \\ []) when is_binary(script) do
    case shell_command(Keyword.get(opts, :shell)) do
      {exe, prefix_args} -> run(exe, prefix_args ++ [script], opts)
      nil -> {:error, :shell_not_found}
    end
  end

  @doc "Protects a port so that if its owner process dies abnormally, the OS process tree is terminated."
  @spec protect(port()) :: :ok
  def protect(port) when is_port(port) do
    owner = self()
    pid = os_pid(port)

    spawn(fn ->
      Process.monitor(owner)
      :erlang.monitor(:port, port)

      receive do
        {:DOWN, _ref, :process, ^owner, _reason} -> kill_tree(pid)
        {:DOWN, _ref, :port, ^port, _reason} -> :ok
      end
    end)

    :ok
  end

  @doc "Stops a running port, kills its OS process tree, and flushes residual port messages."
  @spec stop(port()) :: :ok
  def stop(port) when is_port(port) do
    pid = os_pid(port)
    if pid, do: kill_tree(pid)
    safe_close(port)
    flush_port(port)
    :ok
  end

  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  @doc "Terminates a process and its children in an OS-appropriate way."
  @spec kill_tree(pos_integer() | nil) :: :ok
  def kill_tree(nil), do: :ok

  def kill_tree(pid) when is_integer(pid) and pid > 0 do
    case platform() do
      :windows ->
        System.cmd("taskkill", ["/PID", Integer.to_string(pid), "/T", "/F"], stderr_to_stdout: true)

      _ ->
        # Try process group first, then direct PID as fallback.
        System.cmd("kill", ["-TERM", "--", "-#{pid}"], stderr_to_stdout: true)
        System.cmd("kill", ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)
        Process.sleep(50)
        System.cmd("kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
        System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc "Resolves an executable name or absolute path."
  @spec resolve_executable(String.t()) :: String.t() | nil
  def resolve_executable(executable) do
    cond do
      File.regular?(executable) -> Path.expand(executable)
      true -> System.find_executable(executable)
    end
  end

  defp shell_command(:pwsh), do: find_shell([{"pwsh", ["-NoProfile", "-Command"]}, {"powershell", ["-NoProfile", "-Command"]}])
  defp shell_command(:bash), do: find_shell([{"bash", ["-lc"]}, {"sh", ["-c"]}])

  defp shell_command(_) do
    case platform() do
      :windows -> find_shell([{"pwsh", ["-NoProfile", "-Command"]}, {"powershell", ["-NoProfile", "-Command"]}, {"bash", ["-lc"]}])
      _ -> find_shell([{"bash", ["-lc"]}, {"sh", ["-c"]}])
    end
  end

  defp find_shell(candidates) do
    Enum.find_value(candidates, fn {exe, args} ->
      if resolve_executable(exe), do: {exe, args}, else: nil
    end)
  end

  defp build_port_opts(args, opts) do
    base = [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      {:args, args}
    ]

    base
    |> maybe_opt(Keyword.get(opts, :stderr_to_stdout, false), :stderr_to_stdout)
    |> maybe_line(Keyword.get(opts, :line, 1_048_576))
    |> maybe_cd(Keyword.get(opts, :cd))
    |> maybe_env(Keyword.get(opts, :env))
  end

  defp maybe_opt(opts, true, flag), do: [flag | opts]
  defp maybe_opt(opts, _, _flag), do: opts

  defp maybe_line(opts, false), do: opts
  defp maybe_line(opts, bytes) when is_integer(bytes) and bytes > 0, do: [{:line, bytes} | opts]

  defp maybe_cd(opts, nil), do: opts
  defp maybe_cd(opts, dir) when is_binary(dir), do: [{:cd, String.to_charlist(dir)} | opts]

  @sanitized_otp_vars ~w(
    ROOTDIR BINDIR EMU PROGNAME ERL_PROG ERL_AFLAGS ERL_ZFLAGS
    ELIXIR_ERL_OPTIONS MIX_ENV MIX_BUILD_PATH MIX_DEPS_PATH CRESCENDO_CONFIG
  )

  defp maybe_env(opts, env) do
    sanitized =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&(String.starts_with?(&1, "RELEASE_") or &1 in @sanitized_otp_vars))
      |> Enum.map(&{String.to_charlist(&1), false})

    cleaned_path = sanitize_path()

    custom =
      case env do
        nil ->
          []

        map_or_list when is_map(map_or_list) or is_list(map_or_list) ->
          Enum.map(map_or_list, fn
            {k, nil} -> {String.to_charlist(to_string(k)), false}
            {k, v} -> {String.to_charlist(to_string(k)), String.to_charlist(to_string(v))}
          end)
      end

    [{:env, sanitized ++ cleaned_path ++ custom} | opts]
  end

  defp sanitize_path do
    case {System.get_env("RELEASE_ROOT"), System.get_env("PATH")} do
      {root, path} when is_binary(root) and root != "" and is_binary(path) ->
        sep = if platform() == :windows, do: ";", else: ":"

        cleaned =
          path
          |> String.split(sep, trim: true)
          |> Enum.reject(&String.starts_with?(&1, root))
          |> Enum.join(sep)

        [{~c"PATH", String.to_charlist(cleaned)}]

      _ ->
        []
    end
  end

  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      _ -> nil
    end
  end

  defp safe_close(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp parse_output_mode(opts) do
    cond do
      is_integer(opts[:retain_tail_bytes]) and opts[:retain_tail_bytes] > 0 ->
        {:retain_tail, opts[:retain_tail_bytes]}

      is_integer(opts[:retain_head_bytes]) and opts[:retain_head_bytes] > 0 ->
        {:retain_head, opts[:retain_head_bytes]}

      is_integer(opts[:output_limit]) and opts[:output_limit] > 0 ->
        {:abort, opts[:output_limit]}

      true ->
        :unlimited
    end
  end

  defp collect(port, acc, deadline, mode) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        {^port, {:data, chunk}} when is_binary(chunk) ->
          case append_chunk(acc, chunk, mode) do
            {:ok, next} -> collect(port, next, deadline, mode)
            {:error, reason} -> {:error, reason}
          end

        {^port, {:exit_status, status}} ->
          {:ok, {acc, status}}
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp append_chunk(acc, chunk, :unlimited), do: {:ok, acc <> chunk}

  defp append_chunk(acc, chunk, {:abort, limit}) do
    next = acc <> chunk

    if byte_size(next) > limit do
      {:error, {:output_limit, binary_part(next, 0, limit)}}
    else
      {:ok, next}
    end
  end

  defp append_chunk(acc, chunk, {:retain_tail, limit}) do
    next = acc <> chunk

    if byte_size(next) > limit do
      {:ok, binary_part(next, byte_size(next) - limit, limit)}
    else
      {:ok, next}
    end
  end

  defp append_chunk(acc, chunk, {:retain_head, limit}) do
    remaining = limit - byte_size(acc)

    cond do
      remaining <= 0 -> {:ok, acc}
      byte_size(chunk) <= remaining -> {:ok, acc <> chunk}
      true -> {:ok, acc <> binary_part(chunk, 0, remaining)}
    end
  end
end
