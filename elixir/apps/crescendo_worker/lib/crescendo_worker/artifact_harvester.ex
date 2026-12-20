defmodule CrescendoWorker.ArtifactHarvester do
  @moduledoc """
  Discovers newly created or modified image artifacts (`.png`, `.jpg`, `.jpeg`, `.webp`, `.gif`)
  across a lease's artifact directory, workspace, and configured evidence roots, and streams
  them to Master (via direct local callback or mTLS HTTP PUT).
  """

  require Logger

  alias CrescendoCore.DiskStats

  @default_max_images 24
  @default_max_bytes 8_388_608
  @default_min_bytes 64
  @default_max_walk_entries 25_000

  @skip_dirs MapSet.new([
               ".git",
               "target",
               "_build",
               "deps",
               "node_modules",
               ".cargo",
               "cargo-target",
               ".elixir_ls",
               ".trash"
             ])

  @type image_entry :: %{
          path: Path.t(),
          filename: String.t(),
          rel_path: String.t(),
          content_type: String.t(),
          bytes: binary(),
          byte_size: non_neg_integer(),
          captured_at: String.t()
        }

  @doc "Scans `roots` for newly created/modified valid images since `since_unix`, returning `{entries, next_seen}`."
  @spec scan_new_images([Path.t()], integer(), map(), keyword()) :: {[image_entry()], map()}
  def scan_new_images(roots, since_unix, seen \\ %{}, opts \\ []) when is_list(roots) and is_integer(since_unix) and is_map(seen) do
    max_images = Keyword.get(opts, :max_images, @default_max_images)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    min_bytes = Keyword.get(opts, :min_bytes, @default_min_bytes)
    max_entries = Keyword.get(opts, :max_walk_entries, @default_max_walk_entries)

    valid_roots =
      roots
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.filter(&File.dir?/1)

    init = %{
      entries: [],
      seen: seen,
      since_unix: since_unix,
      max_images: max_images,
      max_bytes: max_bytes,
      min_bytes: min_bytes,
      remaining_walk: max_entries
    }

    final =
      Enum.reduce(valid_roots, init, fn root, acc ->
        walk_root(root, [root], acc)
      end)

    {Enum.reverse(final.entries), final.seen}
  end

  @doc "Runs a single scan across `roots` and invokes `on_artifact.(entry)` for each newly discovered image."
  @spec harvest_once([Path.t()], integer(), map(), (image_entry() -> any()), keyword()) :: map()
  def harvest_once(roots, since_unix, seen, on_artifact, opts \\ []) when is_function(on_artifact, 1) do
    {entries, next_seen} = scan_new_images(roots, since_unix, seen, opts)

    Enum.each(entries, fn entry ->
      try do
        on_artifact.(entry)
      rescue
        e -> Logger.debug("Artifact callback failed for #{entry.filename}: #{Exception.message(e)}")
      end
    end)

    next_seen
  end

  @doc "Uploads a harvested image artifact to Linux Master's mTLS `PUT /cluster/artifacts/:lease_id/:name` endpoint."
  @spec upload_remote(String.t(), String.t(), image_entry(), keyword()) :: :ok | {:error, term()}
  def upload_remote(artifact_base_url, lease_id, entry, ssl_opts \\ [])
      when is_binary(artifact_base_url) and is_binary(lease_id) and is_map(entry) do
    url =
      "#{String.trim_trailing(artifact_base_url, "/")}/#{URI.encode_www_form(lease_id)}/#{URI.encode_www_form(entry.filename)}"

    headers = [
      {"content-type", entry.content_type},
      {"x-crescendo-rel-path", entry.rel_path},
      {"x-crescendo-captured-at", entry.captured_at}
    ]

    req_opts =
      [
        body: entry.bytes,
        headers: headers,
        receive_timeout: 15_000,
        retry: false
      ]
      |> maybe_put_ssl(url, ssl_opts)

    case Req.put(url, req_opts) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_put_ssl(opts, "https://" <> _, ssl_opts) when ssl_opts != [] do
    Keyword.put(opts, :connect_options, transport_opts: ssl_opts)
  end

  defp maybe_put_ssl(opts, _, _), do: opts

  defp walk_root(_root, [], acc), do: acc
  defp walk_root(_root, _queue, %{remaining_walk: rem} = acc) when rem <= 0, do: acc

  defp walk_root(root, [curr | rest], acc) do
    if map_size(acc.seen) >= acc.max_images do
      acc
    else
      acc = %{acc | remaining_walk: acc.remaining_walk - 1}
      handle_path(root, curr, rest, acc)
    end
  end

  defp handle_path(root, curr, rest, acc) do
    case File.lstat(curr, time: :posix) do
      {:ok, %File.Stat{type: :directory}} ->
        children = list_child_paths(curr, curr == root)
        walk_root(root, children ++ rest, acc)

      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} ->
        next_acc = maybe_collect_image(root, curr, size, mtime, acc)
        walk_root(root, rest, next_acc)

      _ ->
        walk_root(root, rest, acc)
    end
  end

  defp list_child_paths(dir, is_root?) do
    base = Path.basename(dir)

    if not is_root? and (MapSet.member?(@skip_dirs, base) or String.starts_with?(base, ".trash-")) do
      []
    else
      case File.ls(dir) do
        {:ok, names} ->
          names
          |> Enum.reject(&MapSet.member?(@skip_dirs, &1))
          |> Enum.map(&Path.join(dir, &1))

        {:error, _} ->
          []
      end
    end
  end

  defp maybe_collect_image(root, path, size, mtime, acc) do
    filename = Path.basename(path)
    sig = {mtime, size}

    cond do
      not DiskStats.image_extension?(filename) ->
        acc

      size < acc.min_bytes or size > acc.max_bytes ->
        acc

      mtime < acc.since_unix - 1 ->
        acc

      Map.get(acc.seen, path) == sig ->
        acc

      true ->
        read_and_record(root, path, filename, size, mtime, sig, acc)
    end
  end

  defp read_and_record(root, path, filename, size, mtime, sig, acc) do
    with {:ok, bytes} <- File.read(path),
         {:ok, content_type} <- DiskStats.image_content_type(filename, bytes) do
      entry = %{
        path: path,
        filename: filename,
        rel_path: Path.relative_to(path, root),
        content_type: content_type,
        bytes: bytes,
        byte_size: size,
        captured_at: mtime |> DateTime.from_unix!(:second) |> DateTime.to_iso8601()
      }

      %{acc | entries: [entry | acc.entries], seen: Map.put(acc.seen, path, sig)}
    else
      _ -> acc
    end
  end
end
