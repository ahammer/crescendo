defmodule CrescendoCore.DiskStats do
  @moduledoc """
  Cross-platform filesystem usage telemetry, safe directory sizing,
  compiled-binary detection, and image content-type verification.
  """

  alias CrescendoCore.Runtime.ProcessControl

  @default_min_binary_bytes 10_485_760
  @default_max_walk_entries 50_000

  @type disk_info :: %{
          mount: String.t(),
          total_bytes: non_neg_integer(),
          used_bytes: non_neg_integer(),
          free_bytes: non_neg_integer(),
          used_percent: float(),
          observed_at: String.t()
        }

  @doc "Returns live disk usage statistics for the filesystem hosting `path`."
  @spec stat_path(Path.t()) :: {:ok, disk_info()} | {:error, term()}
  def stat_path(path) when is_binary(path) do
    target = existing_ancestor(Path.expand(path))

    case ProcessControl.platform() do
      :windows -> stat_windows(target)
      _ -> stat_posix(target)
    end
  end

  @doc "Parses POSIX `df -Pk` output into a normalized disk usage map."
  @spec parse_df_output(String.t()) :: {:ok, disk_info()} | {:error, term()}
  def parse_df_output(output) when is_binary(output) do
    lines = output |> String.split(~r/\r?\n/, trim: true)

    case List.last(lines) do
      nil ->
        {:error, :empty_df_output}

      line ->
        parse_df_line(line)
    end
  end

  @doc "Parses Windows PowerShell DriveInfo JSON output into a normalized disk usage map."
  @spec parse_windows_disk_json(String.t()) :: {:ok, disk_info()} | {:error, term()}
  def parse_windows_disk_json(output) when is_binary(output) do
    with {:ok, %{"TotalSize" => total, "AvailableFreeSpace" => free} = map}
         when is_integer(total) and is_integer(free) and total > 0 <- Jason.decode(String.trim(output)) do
      used = max(total - free, 0)
      used_pct = Float.round(used * 100.0 / total, 1)

      {:ok,
       %{
         mount: to_string(map["Name"] || "C:\\"),
         total_bytes: total,
         used_bytes: used,
         free_bytes: free,
         used_percent: used_pct,
         observed_at: DateTime.to_iso8601(DateTime.utc_now())
       }}
    else
      _ -> {:error, :invalid_windows_disk_json}
    end
  end

  @doc "Recursively calculates total regular-file bytes under `path` without following symlinks."
  @spec dir_size_bytes(Path.t(), keyword()) :: non_neg_integer()
  def dir_size_bytes(path, opts \\ []) when is_binary(path) do
    max_entries = Keyword.get(opts, :max_entries, @default_max_walk_entries)
    {bytes, _count} = walk_size([Path.expand(path)], 0, 0, max_entries)
    bytes
  end

  @doc """
  Returns true iff `path` is a regular file (not a symlink) at least `min_bytes` large
  whose leading magic bytes match a compiled ELF, PE/COFF, or Mach-O executable.
  """
  @spec compiled_binary?(Path.t(), keyword()) :: boolean()
  def compiled_binary?(path, opts \\ []) when is_binary(path) do
    min_bytes = Keyword.get(opts, :min_bytes, @default_min_binary_bytes)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size >= min_bytes ->
        has_executable_magic?(path)

      _ ->
        false
    end
  end

  @doc "Verifies that `filename` and `bytes` represent a supported image format (PNG, JPEG, WEBP, GIF)."
  @spec image_content_type(String.t(), binary()) :: {:ok, String.t()} | :error
  def image_content_type(filename, bytes) when is_binary(filename) and is_binary(bytes) do
    ext = filename |> Path.extname() |> String.downcase()
    detect_image_magic(ext, bytes)
  end

  @doc "Returns true if `filename` has a supported image extension."
  @spec image_extension?(String.t()) :: boolean()
  def image_extension?(filename) when is_binary(filename) do
    String.downcase(Path.extname(filename)) in [".png", ".jpg", ".jpeg", ".webp", ".gif"]
  end

  defp stat_posix(target) do
    case ProcessControl.run("df", ["-Pk", target], timeout_ms: 5_000, stdin: :null) do
      {:ok, {out, 0}} -> parse_df_output(out)
      {:ok, {out, code}} -> {:error, {:df_failed, code, String.slice(out, 0, 200)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stat_windows(target) do
    escaped = String.replace(target, "'", "''")

    script =
      "$d = [System.IO.DriveInfo]::new((Split-Path -Qualifier (Resolve-Path '#{escaped}').Path)); " <>
        "@{Name=$d.Name;TotalSize=$d.TotalSize;AvailableFreeSpace=$d.AvailableFreeSpace} | ConvertTo-Json -Compress"

    case ProcessControl.run_shell(script, shell: :pwsh, timeout_ms: 5_000) do
      {:ok, {out, 0}} -> parse_windows_disk_json(out)
      {:ok, {out, code}} -> {:error, {:win_disk_failed, code, String.slice(out, 0, 200)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_df_line(line) do
    parts = String.split(line, ~r/\s+/, trim: true)

    with [_, total_s, used_s, avail_s, _pct_s | mount_parts] <- parts,
         {total_kb, ""} <- Integer.parse(total_s),
         {used_kb, ""} <- Integer.parse(used_s),
         {avail_kb, ""} <- Integer.parse(avail_s),
         true <- total_kb > 0 do
      total_bytes = total_kb * 1024
      used_bytes = used_kb * 1024
      free_bytes = avail_kb * 1024
      denom = max(used_bytes + free_bytes, 1)
      used_pct = Float.round(used_bytes * 100.0 / denom, 1)

      {:ok,
       %{
         mount: Enum.join(mount_parts, " "),
         total_bytes: total_bytes,
         used_bytes: used_bytes,
         free_bytes: free_bytes,
         used_percent: used_pct,
         observed_at: DateTime.to_iso8601(DateTime.utc_now())
       }}
    else
      _ -> {:error, {:unparseable_df_line, line}}
    end
  end

  defp existing_ancestor(path) do
    if File.exists?(path) do
      path
    else
      parent = Path.dirname(path)
      if parent == path, do: path, else: existing_ancestor(parent)
    end
  end

  defp walk_size([], bytes, count, _max), do: {bytes, count}
  defp walk_size(_queue, bytes, count, max) when count >= max, do: {bytes, count}

  defp walk_size([curr | rest], bytes, count, max) do
    case File.lstat(curr) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        walk_size(rest, bytes + size, count + 1, max)

      {:ok, %File.Stat{type: :directory}} ->
        children =
          case File.ls(curr) do
            {:ok, names} -> Enum.map(names, &Path.join(curr, &1))
            {:error, _} -> []
          end

        walk_size(children ++ rest, bytes, count + 1, max)

      _ ->
        walk_size(rest, bytes, count + 1, max)
    end
  end

  defp has_executable_magic?(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, 4) do
            <<0x7F, "ELF">> -> true
            <<"MZ", _, _>> -> true
            <<0xCF, 0xFA, 0xED, 0xFE>> -> true
            <<0xFE, 0xED, 0xFA, 0xCF>> -> true
            <<0xCE, 0xFA, 0xED, 0xFE>> -> true
            <<0xFE, 0xED, 0xFA, 0xCE>> -> true
            <<0xCA, 0xFE, 0xBA, 0xBE>> -> true
            _ -> false
          end
        after
          File.close(io)
        end

      {:error, _} ->
        false
    end
  end

  defp detect_image_magic(".png", <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>), do: {:ok, "image/png"}
  defp detect_image_magic(ext, <<0xFF, 0xD8, 0xFF, _::binary>>) when ext in [".jpg", ".jpeg"], do: {:ok, "image/jpeg"}
  defp detect_image_magic(".webp", <<"RIFF", _::32, "WEBP", _::binary>>), do: {:ok, "image/webp"}
  defp detect_image_magic(".gif", <<"GIF87a", _::binary>>), do: {:ok, "image/gif"}
  defp detect_image_magic(".gif", <<"GIF89a", _::binary>>), do: {:ok, "image/gif"}
  defp detect_image_magic(_, _), do: :error
end
