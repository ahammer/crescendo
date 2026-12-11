defmodule CrescendoMaster.Repo.Migrations.CreateV2Schema do
  use Ecto.Migration

  def change do
    create table(:projects, primary_key: false) do
      add(:id, :string, primary_key: true)
      add(:name, :string, null: false)
      add(:repo_slug, :string, null: false)
      add(:default_branch, :string, null: false, default: "main")
      add(:weight, :integer, null: false, default: 1)
      add(:cap, :integer)
      add(:research_exclusive, :string, null: false, default: "project")
      add(:autopilot_merge, :boolean, null: false, default: false)
      add(:auto_promote_min_score, :float, null: false, default: 4.0)
      add(:redact, :boolean, null: false, default: false)
      add(:enabled, :boolean, null: false, default: true)
      add(:config_json, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create table(:work_items) do
      add(:key, :string, null: false)
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all), null: false)
      add(:source, :string, null: false, default: "operator")
      add(:state, :string, null: false, default: "ready")
      add(:title, :string, null: false)
      add(:description, :text, default: "")
      add(:acceptance_criteria, :text, default: "")
      add(:workpad, :text, default: "")
      add(:complexity, :string)
      add(:risk, :string)
      add(:platform, :string, null: false, default: "any")
      add(:required_capabilities, {:array, :string}, null: false, default: [])
      add(:priority_score, :float, null: false, default: 3.0)
      add(:attempt_count, :integer, null: false, default: 0)
      add(:max_attempts, :integer, null: false, default: 3)
      add(:pr_number, :integer)
      add(:pr_url, :string)
      add(:pr_head_sha, :string)
      add(:branch_name, :string)
      add(:author_provider, :string)
      add(:author_model, :string)
      add(:author_family, :string)
      add(:retired_reason, :text)
      add(:metadata, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:work_items, [:key]))
    create(index(:work_items, [:project_id, :state]))
    create(index(:work_items, [:state, :priority_score]))

    create table(:work_item_dependencies) do
      add(:work_item_id, references(:work_items, on_delete: :delete_all), null: false)
      add(:depends_on_id, references(:work_items, on_delete: :delete_all), null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:work_item_dependencies, [:work_item_id, :depends_on_id]))

    create table(:scorecards) do
      add(:work_item_id, references(:work_items, on_delete: :delete_all), null: false)
      add(:origin, :string, null: false)
      add(:impact, :integer, null: false, default: 3)
      add(:confidence, :integer, null: false, default: 3)
      add(:effort, :integer, null: false, default: 3)
      add(:alignment, :integer, null: false, default: 3)
      add(:composite_score, :float, null: false)
      add(:rationale, :text, default: "")
      add(:evidence_refs, {:array, :string}, null: false, default: [])
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:scorecards, [:work_item_id]))

    create table(:runs) do
      add(:run_uid, :string, null: false)
      add(:work_item_id, references(:work_items, on_delete: :delete_all))
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all), null: false)
      add(:lease_id, :string)
      add(:node_id, :string, null: false)
      add(:node_os, :string, null: false)
      add(:role, :string, null: false)
      add(:provider, :string, null: false)
      add(:pool_id, :string, null: false)
      add(:model, :string, null: false)
      add(:effort, :string)
      add(:status, :string, null: false, default: "running")
      add(:input_tokens, :integer, null: false, default: 0)
      add(:cached_tokens, :integer, null: false, default: 0)
      add(:output_tokens, :integer, null: false, default: 0)
      add(:thinking_tokens, :integer, null: false, default: 0)
      add(:estimated_cost_usd_micro, :integer, null: false, default: 0)
      add(:transcript_path, :string)
      add(:artifacts, :map, null: false, default: %{})
      add(:error_reason, :text)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:finished_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:runs, [:run_uid]))
    create(index(:runs, [:work_item_id]))
    create(index(:runs, [:project_id, :started_at]))

    create table(:council_sessions) do
      add(:work_item_id, references(:work_items, on_delete: :nilify_all))
      add(:project_id, references(:projects, type: :string, on_delete: :delete_all))
      add(:topic, :string, null: false)
      add(:trigger_reason, :string, null: false, default: "selective")
      add(:quorum_status, :string, null: false, default: "full")
      add(:chair_provider, :string, null: false)
      add(:chair_model, :string, null: false)
      add(:decision, :map, null: false, default: %{})
      add(:disagreement_summary, :text, default: "")
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:council_sessions, [:work_item_id]))

    create table(:council_ballots) do
      add(:council_session_id, references(:council_sessions, on_delete: :delete_all), null: false)
      add(:provider, :string, null: false)
      add(:model, :string, null: false)
      add(:status, :string, null: false)
      add(:opinion, :map, null: false, default: %{})
      add(:duration_ms, :integer, null: false, default: 0)
      add(:error_reason, :text)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:council_ballots, [:council_session_id]))

    create table(:verification_matrices) do
      add(:work_item_id, references(:work_items, on_delete: :delete_all), null: false)
      add(:pr_head_sha, :string, null: false)
      add(:status, :string, null: false, default: "running")
      add(:target_platforms, {:array, :string}, null: false, default: [])
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:verification_matrices, [:work_item_id, :pr_head_sha]))

    create table(:verification_results) do
      add(:matrix_id, references(:verification_matrices, on_delete: :delete_all), null: false)
      add(:platform, :string, null: false)
      add(:node_id, :string)
      add(:status, :string, null: false)
      add(:duration_ms, :integer, null: false, default: 0)
      add(:summary, :text, default: "")
      add(:artifacts, :map, null: false, default: %{})
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:verification_results, [:matrix_id]))

    create table(:reviews) do
      add(:work_item_id, references(:work_items, on_delete: :delete_all), null: false)
      add(:pr_head_sha, :string, null: false)
      add(:provider, :string, null: false)
      add(:model, :string, null: false)
      add(:family, :string, null: false)
      add(:distinct_family, :boolean, null: false, default: true)
      add(:verdict, :string, null: false)
      add(:summary, :text, default: "")
      add(:findings, :map, null: false, default: %{})
      add(:github_comment_id, :string)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:reviews, [:work_item_id, :pr_head_sha]))

    create table(:quota_snapshots) do
      add(:pool_id, :string, null: false)
      add(:provider, :string, null: false)
      add(:plan, :string)
      add(:windows, :map, null: false, default: %{})
      add(:observed_at, :utc_datetime_usec, null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:quota_snapshots, [:pool_id, :observed_at]))

    execute(
      """
      CREATE VIRTUAL TABLE work_items_fts USING fts5(
        key, title, description, acceptance_criteria,
        content='work_items', content_rowid='id'
      );
      """,
      "DROP TABLE IF EXISTS work_items_fts;"
    )

    execute(
      """
      CREATE TRIGGER work_items_ai AFTER INSERT ON work_items BEGIN
        INSERT INTO work_items_fts(rowid, key, title, description, acceptance_criteria)
        VALUES (new.id, new.key, new.title, new.description, new.acceptance_criteria);
      END;
      """,
      "DROP TRIGGER IF EXISTS work_items_ai;"
    )

    execute(
      """
      CREATE TRIGGER work_items_au AFTER UPDATE ON work_items BEGIN
        INSERT INTO work_items_fts(work_items_fts, rowid, key, title, description, acceptance_criteria)
        VALUES('delete', old.id, old.key, old.title, old.description, old.acceptance_criteria);
        INSERT INTO work_items_fts(rowid, key, title, description, acceptance_criteria)
        VALUES (new.id, new.key, new.title, new.description, new.acceptance_criteria);
      END;
      """,
      "DROP TRIGGER IF EXISTS work_items_au;"
    )

    execute(
      """
      CREATE TRIGGER work_items_ad AFTER DELETE ON work_items BEGIN
        INSERT INTO work_items_fts(work_items_fts, rowid, key, title, description, acceptance_criteria)
        VALUES('delete', old.id, old.key, old.title, old.description, old.acceptance_criteria);
      END;
      """,
      "DROP TRIGGER IF EXISTS work_items_ad;"
    )
  end
end
