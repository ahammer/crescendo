defmodule CrescendoMaster.Schema.Artifact do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @source_kinds ~w(lease delivery verification report_card)

  schema "artifacts" do
    field(:uid, :string)
    field(:lease_id, :string)
    field(:node_id, :string)
    field(:node_os, :string, default: "linux")
    field(:source_kind, :string, default: "lease")
    field(:filename, :string)
    field(:rel_path, :string, default: "")
    field(:content_type, :string)
    field(:byte_size, :integer, default: 0)
    field(:storage_path, :string)
    field(:sha256, :string)
    field(:captured_at, :utc_datetime_usec)
    field(:expires_at, :utc_datetime_usec)

    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)
    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    belongs_to(:run, CrescendoMaster.Schema.Run)
    belongs_to(:cycle, CrescendoMaster.Schema.Cycle)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(artifact, attrs) do
    artifact
    |> cast(attrs, [
      :uid,
      :project_id,
      :work_item_id,
      :run_id,
      :cycle_id,
      :lease_id,
      :node_id,
      :node_os,
      :source_kind,
      :filename,
      :rel_path,
      :content_type,
      :byte_size,
      :storage_path,
      :sha256,
      :captured_at,
      :expires_at
    ])
    |> validate_required([
      :uid,
      :node_id,
      :node_os,
      :source_kind,
      :filename,
      :content_type,
      :byte_size,
      :storage_path,
      :sha256,
      :captured_at,
      :expires_at
    ])
    |> validate_inclusion(:source_kind, @source_kinds)
    |> unique_constraint(:uid)
  end
end

defmodule CrescendoMaster.Schema.ProgressSample do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "progress_samples" do
    field(:observed_at, :utc_datetime_usec)
    field(:active_leases, :integer, default: 0)
    field(:online_slots, :integer, default: 0)
    field(:items_ready, :integer, default: 0)
    field(:items_in_progress, :integer, default: 0)
    field(:items_verifying, :integer, default: 0)
    field(:items_done_24h, :integer, default: 0)
    field(:items_retired_24h, :integer, default: 0)
    field(:master_disk_free_bytes, :integer)
    field(:master_disk_used_percent, :float)
    field(:node_disks, :map, default: %{})
    field(:quota_remaining, :map, default: %{})

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(sample, attrs) do
    sample
    |> cast(attrs, [
      :observed_at,
      :active_leases,
      :online_slots,
      :items_ready,
      :items_in_progress,
      :items_verifying,
      :items_done_24h,
      :items_retired_24h,
      :master_disk_free_bytes,
      :master_disk_used_percent,
      :node_disks,
      :quota_remaining
    ])
    |> validate_required([:observed_at])
  end
end
