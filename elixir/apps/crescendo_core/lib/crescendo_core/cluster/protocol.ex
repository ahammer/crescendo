defmodule CrescendoCore.Cluster.Protocol do
  @moduledoc """
  Versioned (v1) JSON wire protocol for Master<->Worker communication over mTLS WebSockets.
  """

  @protocol_version 1

  @valid_types ~w(
    node.hello
    node.welcome
    node.heartbeat
    node.drain
    node.undrain
    task.assign
    task.turn
    task.cancel
    task.ack
    task.phase
    task.event
    task.turn_result
    quota.probe_request
    quota.probe_result
    workspace.remove
    hygiene.sweep
    rpc.request
    rpc.response
  )

  @type frame :: %{
          required(:v) => pos_integer(),
          required(:type) => String.t(),
          required(:payload) => map(),
          optional(:id) => String.t() | nil,
          optional(:ts) => String.t()
        }

  @doc "Returns the current protocol version."
  @spec version() :: pos_integer()
  def version, do: @protocol_version

  @doc "Builds and JSON-encodes a protocol frame."
  @spec encode(String.t(), map(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def encode(type, payload \\ %{}, id \\ nil) when is_binary(type) and is_map(payload) do
    if type in @valid_types do
      frame = %{
        "v" => @protocol_version,
        "type" => type,
        "id" => id,
        "ts" => DateTime.to_iso8601(DateTime.utc_now()),
        "payload" => payload
      }

      Jason.encode(frame)
    else
      {:error, {:unknown_frame_type, type}}
    end
  end

  @doc "Encodes a protocol frame, raising on error."
  @spec encode!(String.t(), map(), String.t() | nil) :: String.t()
  def encode!(type, payload \\ %{}, id \\ nil) do
    {:ok, json} = encode(type, payload, id)
    json
  end

  @doc "Decodes and validates a JSON protocol frame."
  @spec decode(String.t()) :: {:ok, frame()} | {:error, term()}
  def decode(json) when is_binary(json) do
    with {:ok, %{"v" => @protocol_version, "type" => type, "payload" => payload} = map}
         when is_binary(type) and is_map(payload) <- Jason.decode(json),
         true <- type in @valid_types do
      {:ok, %{v: @protocol_version, type: type, id: map["id"], ts: map["ts"], payload: payload}}
    else
      {:ok, %{"v" => other}} when other != @protocol_version -> {:error, {:unsupported_protocol_version, other}}
      {:ok, _} -> {:error, :invalid_frame}
      false -> {:error, :unknown_frame_type}
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end
end
