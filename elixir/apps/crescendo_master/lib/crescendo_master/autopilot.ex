defmodule CrescendoMaster.Autopilot do
  @moduledoc """
  Loads per-repository `.crescendo/autopilot/` folders (`autopilot.yml`, `guidelines.md`,
  `tasks/*.md`), evaluates task due times (`every` / `at`), and records scorecard proposals
  into Master's native SQLite `inbox`.
  """

  @type task_spec :: %{
          name: String.t(),
          focus: String.t(),
          every_seconds: pos_integer(),
          when_mode: String.t(),
          platform: String.t(),
          required_capabilities: [String.t()],
          prompt: String.t()
        }

  @doc "Loads a `.crescendo/autopilot` directory from disk."
  @spec load_dir(Path.t()) :: {:ok, %{guidelines: String.t(), tasks: [task_spec()]}} | {:error, term()}
  def load_dir(dir) when is_binary(dir) do
    exp = Path.expand(dir)

    if File.dir?(exp) do
      defaults = read_defaults(Path.join(exp, "autopilot.yml"))
      guidelines_path = Path.join(exp, Map.get(defaults, "guidelines", "guidelines.md"))
      guidelines = if File.regular?(guidelines_path), do: File.read!(guidelines_path), else: ""

      tasks =
        exp
        |> Path.join("tasks/*.md")
        |> Path.wildcard()
        |> Enum.sort()
        |> Enum.flat_map(&parse_task_file(&1, defaults))

      {:ok, %{guidelines: guidelines, tasks: tasks}}
    else
      {:error, :autopilot_dir_not_found}
    end
  end

  @doc "Parses an interval string (`30m`, `6h`, `1d`, `2w`) into seconds."
  @spec parse_interval(String.t() | integer()) :: pos_integer()
  def parse_interval(secs) when is_integer(secs) and secs > 0, do: secs

  def parse_interval(str) when is_binary(str) do
    case Regex.run(~r/^\s*(\d+)\s*([smhdw])\s*$/i, str) do
      [_, n, unit] ->
        val = String.to_integer(n)

        case String.downcase(unit) do
          "s" -> max(val, 1)
          "m" -> val * 60
          "h" -> val * 3_600
          "d" -> val * 86_400
          "w" -> val * 604_800
        end

      _ ->
        86_400
    end
  end

  def parse_interval(_), do: 86_400

  @doc "Returns true iff a task with `every_seconds` is due given `last_run_at`."
  @spec due?(task_spec(), DateTime.t() | nil, DateTime.t()) :: boolean()
  def due?(_task, nil, _now), do: true

  def due?(%{every_seconds: every}, %DateTime{} = last_run, %DateTime{} = now) do
    DateTime.diff(now, last_run, :second) >= every
  end

  defp read_defaults(path) do
    if File.regular?(path) do
      case YamlElixir.read_from_file(path) do
        {:ok, %{} = map} -> map
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp parse_task_file(path, repo_defaults) do
    name = path |> Path.basename(".md") |> String.downcase()
    content = File.read!(path)

    case split_front_matter(content) do
      {front, body} ->
        defaults = Map.get(repo_defaults, "defaults", %{})
        every = front["every"] || defaults["every"] || "1d"

        [
          %{
            name: name,
            focus: to_string(front["focus"] || name),
            every_seconds: parse_interval(every),
            when_mode: to_string(front["when"] || defaults["when"] || "idle"),
            platform: to_string(front["platform"] || "any"),
            required_capabilities: List.wrap(front["requires"] || []),
            prompt: String.trim(body)
          }
        ]

      :error ->
        []
    end
  end

  defp split_front_matter(content) do
    case Regex.run(~r/\A---\r?\n(.*?)\r?\n---\r?\n(.*)\z/s, content) do
      [_, yaml, body] ->
        case YamlElixir.read_from_string(yaml) do
          {:ok, %{} = map} -> {map, body}
          _ -> :error
        end

      _ ->
        {%{}, content}
    end
  end
end
