defmodule CrescendoMaster.Repo.Migrations.AddArtifactsAndProgressSamples do
  use Ecto.Migration

  def change do
    create table(:artifacts) do
      add(:uid, :string, null: false)
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all))
      add(:work_item_id, references(:work_items, on_delete: :delete_all))
      add(:run_id, references(:runs, on_delete: :nilify_all))
      add(:cycle_id, references(:cycles, on_delete: :nilify_all))
      add(:lease_id, :string)
      add(:node_id, :string, null: false)
      add(:node_os, :string, null: false, default: "linux")
      add(:source_kind, :string, null: false, default: "lease")
      add(:filename, :string, null: false)
      add(:rel_path, :string, null: false, default: "")
      add(:content_type, :string, null: false)
      add(:byte_size, :integer, null: false, default: 0)
      add(:storage_path, :string, null: false)
      add(:sha256, :string, null: false)
      add(:captured_at, :utc_datetime_usec, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:artifacts, [:uid]))
    create(index(:artifacts, [:captured_at]))
    create(index(:artifacts, [:expires_at]))
    create(index(:artifacts, [:work_item_id, :captured_at]))
    create(index(:artifacts, [:project_id, :captured_at]))
    create(index(:artifacts, [:cycle_id, :captured_at]))
    create(index(:artifacts, [:lease_id, :sha256]))

    create table(:progress_samples) do
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:active_leases, :integer, null: false, default: 0)
      add(:online_slots, :integer, null: false, default: 0)
      add(:items_ready, :integer, null: false, default: 0)
      add(:items_in_progress, :integer, null: false, default: 0)
      add(:items_verifying, :integer, null: false, default: 0)
      add(:items_done_24h, :integer, null: false, default: 0)
      add(:items_retired_24h, :integer, null: false, default: 0)
      add(:master_disk_free_bytes, :integer)
      add(:master_disk_used_percent, :float)
      add(:node_disks, :map, null: false, default: %{})
      add(:quota_remaining, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:progress_samples, [:observed_at]))
  end
end
