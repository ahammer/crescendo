defmodule CrescendoMaster.Routing.PolicyState do
  @moduledoc """
  Atomic operator-owned policy files persisted under `state_root`:
  - `intelligence-policy.json`: global `gain` (`0.0..2.0`) and revision.
  - `frontier-mode.json`: unified provider-agnostic Frontier/Boost permission for work execution
    gating `tier_3` models (Gemini Orchestrator Neon XHigh, Claude Opus 5.6 XHigh, GPT-6.3 Astra XHigh) and Tier-2 floors.
    Disabled by default for work execution (Report Card cycles and code reviews keep Frontier enabled independently).
  """

  @doc "Reads the current global gain policy."
  @spec gain_status(Path.t()) :: map()
  def gain_status(state_root) when is_binary(state_root) do
    file = Path.join(state_root, "intelligence-policy.json")
    default = %{gain: 1.0, revision: "default", version: "gain-v2", error: nil}

    case File.read(file) do
      {:error, :enoent} ->
        default

      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, %{"gain" => g, "revision" => rev}} when is_number(g) and g >= 0 and g <= 2 and is_binary(rev) ->
            %{default | gain: g / 1, revision: rev}

          _ ->
            %{default | error: "intelligence policy is invalid"}
        end

      {:error, _} ->
        %{default | error: "intelligence policy is unreadable"}
    end
  end

  @doc "Atomically sets global gain (`0.0..2.0`)."
  @spec set_gain(Path.t(), number()) :: {:ok, map()} | {:error, String.t()}
  def set_gain(state_root, gain) when is_binary(state_root) and is_number(gain) and gain >= 0 and gain <= 2 do
    rev = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    payload = %{"gain" => gain / 1, "revision" => rev, "updated_at" => DateTime.to_iso8601(DateTime.utc_now())}

    with :ok <- write_atomic_json(Path.join(state_root, "intelligence-policy.json"), payload) do
      {:ok, gain_status(state_root)}
    end
  end

  def set_gain(_state_root, _gain), do: {:error, "gain must be a number between 0.0 and 2.0"}

  @doc "Reads the unified Frontier/Boost permission for work execution (disabled by default unless enabled)."
  @spec frontier_status(Path.t(), DateTime.t()) :: map()
  def frontier_status(state_root, now \\ DateTime.utc_now()) when is_binary(state_root) do
    file = Path.join(state_root, "frontier-mode.json")
    default = %{enabled: false, expires_at: nil, error: nil}

    case File.read(file) do
      {:error, :enoent} ->
        default

      {:ok, raw} ->
        decode_frontier(raw, now, default)

      {:error, _} ->
        %{default | error: "frontier policy is unreadable"}
    end
  end

  @doc "Atomically enables or disables Frontier/Boost permission (persistent when `expires_at` is nil, or timed when an ISO-8601 timestamp/DateTime is provided)."
  @spec set_frontier(Path.t(), boolean(), String.t() | DateTime.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def set_frontier(state_root, enabled, expires_at \\ nil) when is_binary(state_root) and is_boolean(enabled) do
    with {:ok, iso_expiry} <- resolve_expiry(enabled, expires_at) do
      payload = %{"enabled" => enabled, "expires_at" => iso_expiry, "updated_at" => DateTime.to_iso8601(DateTime.utc_now())}

      with :ok <- write_atomic_json(Path.join(state_root, "frontier-mode.json"), payload) do
        {:ok, frontier_status(state_root)}
      end
    end
  end

  defp decode_frontier(raw, now, default) do
    case Jason.decode(raw) do
      {:ok, %{"enabled" => false}} ->
        %{enabled: false, expires_at: nil, error: nil}

      {:ok, %{"enabled" => true, "expires_at" => exp}} when is_binary(exp) ->
        case DateTime.from_iso8601(exp) do
          {:ok, dt, _} ->
            active? = DateTime.compare(dt, now) == :gt
            %{enabled: active?, expires_at: exp, error: nil}

          _ ->
            %{default | error: "frontier expiry is invalid"}
        end

      {:ok, %{"enabled" => true}} ->
        %{enabled: true, expires_at: nil, error: nil}

      _ ->
        %{default | error: "frontier policy is invalid"}
    end
  end

  defp resolve_expiry(false, _), do: {:ok, nil}
  defp resolve_expiry(true, nil), do: {:ok, nil}

  defp resolve_expiry(true, %DateTime{} = dt), do: {:ok, DateTime.to_iso8601(dt)}

  defp resolve_expiry(true, str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> {:ok, DateTime.to_iso8601(dt)}
      _ -> {:error, "expires_at must be a valid ISO-8601 timestamp"}
    end
  end

  defp resolve_expiry(true, _), do: {:error, "invalid expires_at"}

  @doc "Atomically writes a JSON file with 0600 permissions."
  @spec write_atomic_json(Path.t(), map()) :: :ok | {:error, term()}
  def write_atomic_json(path, data) when is_binary(path) and is_map(data) do
    temp = path <> ".#{System.unique_integer([:positive])}.tmp"

    try do
      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(temp, Jason.encode!(data)) do
        _ = File.chmod(temp, 0o600)
        File.rename(temp, path)
      end
    after
      File.rm(temp)
    end
  end
end
