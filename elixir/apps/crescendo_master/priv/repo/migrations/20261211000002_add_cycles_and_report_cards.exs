defmodule CrescendoMaster.Repo.Migrations.AddCyclesAndReportCards do
  use Ecto.Migration

  def change do
    create table(:cycles) do
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all), null: false)
      add(:cycle_number, :integer, null: false)
      add(:state, :string, null: false, default: "report_card")
      add(:target_batch_size, :integer, null: false, default: 9)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:execution_started_at, :utc_datetime_usec)
      add(:deadline_at, :utc_datetime_usec)
      add(:closed_at, :utc_datetime_usec)
      add(:close_reason, :text)
      add(:metrics, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:cycles, [:project_id, :cycle_number]))
    create(index(:cycles, [:project_id, :state]))

    create table(:report_cards) do
      add(:cycle_id, references(:cycles, on_delete: :delete_all), null: false)
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all), null: false)
      add(:source_sha, :string)
      add(:published_sha, :string)
      add(:summary, :text, default: "")
      add(:ratings, :map, null: false, default: %{})
      add(:probe_results, :map, null: false, default: %{})
      add(:evidence_dir, :string)
      add(:markdown, :text, default: "")
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:report_cards, [:cycle_id]))
    create(index(:report_cards, [:project_id, :inserted_at]))

    alter table(:work_items) do
      add(:cycle_id, references(:cycles, on_delete: :nilify_all))
      add(:category, :string)
    end

    create(index(:work_items, [:project_id, :cycle_id]))
  end
end
