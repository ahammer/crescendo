defmodule CrescendoMaster.Schema.Run do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "runs" do
    field(:run_uid, :string)
    field(:lease_id, :string)
    field(:node_id, :string)
    field(:node_os, :string)
    field(:role, :string)
    field(:provider, :string)
    field(:pool_id, :string)
    field(:model, :string)
    field(:effort, :string)
    field(:status, :string, default: "running")
    field(:input_tokens, :integer, default: 0)
    field(:cached_tokens, :integer, default: 0)
    field(:output_tokens, :integer, default: 0)
    field(:thinking_tokens, :integer, default: 0)
    field(:estimated_cost_usd_micro, :integer, default: 0)
    field(:transcript_path, :string)
    field(:artifacts, :map, default: %{})
    field(:error_reason, :string)
    field(:started_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)

    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :run_uid,
      :work_item_id,
      :project_id,
      :lease_id,
      :node_id,
      :node_os,
      :role,
      :provider,
      :pool_id,
      :model,
      :effort,
      :status,
      :input_tokens,
      :cached_tokens,
      :output_tokens,
      :thinking_tokens,
      :estimated_cost_usd_micro,
      :transcript_path,
      :artifacts,
      :error_reason,
      :started_at,
      :finished_at
    ])
    |> validate_required([:run_uid, :project_id, :node_id, :node_os, :role, :provider, :pool_id, :model, :status, :started_at])
    |> unique_constraint(:run_uid)
  end
end
