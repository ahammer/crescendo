defmodule CrescendoCore.Runtime.Event do
  @moduledoc """
  Normalized streaming event emitted by all model providers (`agy`, `claude`, `codex`)
  and streamed identically over the Master<->Worker mTLS WebSocket.
  """

  @type kind ::
          :session_started
          | :turn_started
          | :delta
          | :tool_call
          | :tool_result
          | :turn_completed
          | :quota_observed
          | :rate_limited
          | :error

  @type t :: %__MODULE__{
          kind: kind(),
          provider: atom(),
          timestamp: DateTime.t(),
          payload: map()
        }

  @enforce_keys [:kind, :provider, :timestamp]
  defstruct [:kind, :provider, :timestamp, payload: %{}]

  @valid_kinds ~w(session_started turn_started delta tool_call tool_result turn_completed quota_observed rate_limited error)

  @doc "Constructs a new Runtime.Event stamped with current UTC time."
  @spec new(kind(), atom(), map()) :: t()
  def new(kind, provider, payload \\ %{}) when is_atom(kind) and is_atom(provider) and is_map(payload) do
    %__MODULE__{kind: kind, provider: provider, timestamp: DateTime.utc_now(), payload: payload}
  end

  @doc "Encodes an event to a JSON-serializable map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = ev) do
    %{
      "kind" => Atom.to_string(ev.kind),
      "provider" => Atom.to_string(ev.provider),
      "timestamp" => DateTime.to_iso8601(ev.timestamp),
      "payload" => stringify_keys(ev.payload)
    }
  end

  @doc "Decodes a wire map back into a Runtime.Event."
  @spec from_map(map()) :: {:ok, t()} | {:error, term()}
  def from_map(%{"kind" => kind, "provider" => provider, "timestamp" => ts} = map)
      when kind in @valid_kinds and is_binary(provider) and is_binary(ts) do
    with {:ok, dt, _} <- DateTime.from_iso8601(ts),
         {:ok, prov_atom} <- parse_provider(provider) do
      {:ok,
       %__MODULE__{
         kind: String.to_existing_atom(kind),
         provider: prov_atom,
         timestamp: dt,
         payload: Map.get(map, "payload", %{})
       }}
    end
  end

  def from_map(_), do: {:error, :invalid_runtime_event}

  defp parse_provider("agy"), do: {:ok, :agy}
  defp parse_provider("claude"), do: {:ok, :claude}
  defp parse_provider("codex"), do: {:ok, :codex}
  defp parse_provider("system"), do: {:ok, :system}
  defp parse_provider(_), do: {:error, :unknown_provider}

  defp stringify_keys(map) when is_map(map) do
    map
    |> maybe_from_struct()
    |> Map.new(fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), stringify_keys(v)}
      {k, v} -> {to_string(k), stringify_keys(v)}
    end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(val) when is_atom(val) and val not in [true, false, nil], do: Atom.to_string(val)
  defp stringify_keys(val) when is_binary(val) or is_number(val) or is_boolean(val) or is_nil(val), do: val
  defp stringify_keys(val), do: inspect(val)

  defp maybe_from_struct(%{__struct__: _} = s), do: Map.from_struct(s)
  defp maybe_from_struct(map), do: map
end
