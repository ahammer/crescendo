defmodule CrescendoCore.Runtime.Provider do
  @moduledoc """
  Provider-agnostic behaviour for executing coding agent sessions, probing quotas,
  and discovering available models across `agy`, `claude`, and `codex`.
  """

  alias CrescendoCore.Quota.PoolSnapshot
  alias CrescendoCore.Runtime.Providers.{Agy, Claude, Codex}

  @type provider_id :: :agy | :claude | :codex
  @type session :: map()
  @type turn_result :: %{
          required(:status) => :ok | :error | :rate_limited | :timeout,
          required(:text) => String.t(),
          optional(:structured_output) => map() | list() | nil,
          optional(:conversation_id) => String.t() | nil,
          optional(:usage) => map(),
          optional(:cost_usd_micro) => non_neg_integer(),
          optional(:observed_model) => String.t() | nil,
          optional(:error) => term()
        }

  @callback id() :: provider_id()
  @callback start_session(Path.t(), keyword()) :: {:ok, session()} | {:error, term()}
  @callback run_turn(session(), String.t(), keyword()) :: {:ok, turn_result(), session()} | {:error, term()}
  @callback cancel_turn(session()) :: :ok
  @callback stop_session(session()) :: :ok
  @callback probe_quota(keyword()) :: {:ok, [PoolSnapshot.t()]} | {:error, term()}
  @callback list_models(keyword()) :: {:ok, [map()]} | {:error, term()}
  @callback health_check(keyword()) :: {:ok, map()} | {:error, term()}

  @doc "Resolves a provider id atom or string to its implementing module."
  @spec module_for(provider_id() | String.t()) :: {:ok, module()} | {:error, {:unknown_provider, term()}}
  def module_for(:agy), do: {:ok, Agy}
  def module_for("agy"), do: {:ok, Agy}
  def module_for(:claude), do: {:ok, Claude}
  def module_for("claude"), do: {:ok, Claude}
  def module_for(:codex), do: {:ok, Codex}
  def module_for("codex"), do: {:ok, Codex}
  def module_for(other), do: {:error, {:unknown_provider, other}}

  @doc "Returns all supported provider ids in priority order."
  @spec all_ids() :: [provider_id()]
  def all_ids, do: [:agy, :claude, :codex]
end
