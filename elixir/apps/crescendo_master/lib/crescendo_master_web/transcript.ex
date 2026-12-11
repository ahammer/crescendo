defmodule CrescendoMasterWeb.Transcript do
  @moduledoc """
  Reads bounded recent JSONL transcript events for a work item's latest run.
  """

  alias CrescendoMaster.Schema.{Run, WorkItem}

  @default_limit 200

  @type snapshot :: %{
          run_uid: String.t() | nil,
          events: [term()]
        }

  @type latest_snapshot :: %{
          run_uid: String.t() | nil,
          status: String.t() | nil,
          provider: String.t() | nil,
          model: String.t() | nil,
          events: [term()]
        }

  @doc "Returns `%{run_uid, events}` from the latest run of `item`, bounded to the last `limit` decoded events."
  @spec for_work_item(WorkItem.t(), pos_integer()) :: snapshot()
  def for_work_item(%WorkItem{} = item, limit \\ @default_limit) when is_integer(limit) and limit > 0 do
    item
    |> latest_for_item(limit)
    |> Map.take([:run_uid, :events])
  end

  @doc "Returns latest run metadata (`run_uid`, `status`, `provider`, `model`) and up to `limit` decoded events for `item`."
  @spec latest_for_item(WorkItem.t(), pos_integer()) :: latest_snapshot()
  def latest_for_item(%WorkItem{} = item, limit \\ @default_limit) when is_integer(limit) and limit > 0 do
    case latest_run(item.runs || []) do
      nil ->
        %{run_uid: nil, status: nil, provider: nil, model: nil, events: []}

      %Run{run_uid: run_uid, status: status, provider: provider, model: model, transcript_path: path} ->
        %{
          run_uid: run_uid,
          status: status,
          provider: provider,
          model: model,
          events: read_jsonl(path, limit)
        }
    end
  end

  @doc "Reads and decodes up to the last `limit` JSONL events from `path`, returning `[]` if missing or unreadable."
  @spec read_jsonl(String.t() | nil, pos_integer()) :: [term()]
  def read_jsonl(path, limit \\ @default_limit)

  def read_jsonl(path, limit) when is_binary(path) and path != "" and is_integer(limit) and limit > 0 do
    case File.read(path) do
      {:ok, content} -> decode_tail(content, limit)
      {:error, _reason} -> []
    end
  end

  def read_jsonl(_path, _limit), do: []

  defp latest_run([]), do: nil

  defp latest_run(runs) when is_list(runs) do
    with_transcript = Enum.filter(runs, &has_transcript_path?/1)
    candidates = if with_transcript == [], do: runs, else: with_transcript
    Enum.max_by(candidates, &run_sort_key/1, fn -> nil end)
  end

  defp has_transcript_path?(%Run{transcript_path: path}), do: is_binary(path) and path != ""

  defp run_sort_key(%Run{started_at: %DateTime{} = dt, id: id}) do
    {DateTime.to_unix(dt, :microsecond), id || 0}
  end

  defp run_sort_key(%Run{id: id}), do: {0, id || 0}

  defp decode_tail(content, limit) do
    lines = String.split(content, "\n", trim: true)

    lines
    |> Enum.reduce([], &prepend_decoded_line/2)
    |> Enum.take(limit)
    |> Enum.reverse()
  end

  defp prepend_decoded_line(line, acc) do
    trimmed = String.trim(line)

    if trimmed == "" do
      acc
    else
      decode_json_line(trimmed, acc)
    end
  end

  defp decode_json_line(line, acc) do
    case Jason.decode(line) do
      {:ok, decoded} -> [decoded | acc]
      {:error, _reason} -> acc
    end
  end
end
