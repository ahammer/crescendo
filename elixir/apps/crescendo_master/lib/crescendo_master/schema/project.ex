defmodule CrescendoMaster.Schema.Project do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  @foreign_key_type :string

  schema "projects" do
    field(:name, :string)
    field(:repo_slug, :string)
    field(:default_branch, :string, default: "main")
    field(:weight, :integer, default: 1)
    field(:cap, :integer)
    field(:research_exclusive, :string, default: "project")
    field(:autopilot_merge, :boolean, default: false)
    field(:auto_promote_min_score, :float, default: 4.0)
    field(:redact, :boolean, default: false)
    field(:enabled, :boolean, default: true)
    field(:config_json, :map, default: %{})

    has_many(:work_items, CrescendoMaster.Schema.WorkItem)
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(project, attrs) do
    project
    |> cast(attrs, [
      :id,
      :name,
      :repo_slug,
      :default_branch,
      :weight,
      :cap,
      :research_exclusive,
      :autopilot_merge,
      :auto_promote_min_score,
      :redact,
      :enabled,
      :config_json
    ])
    |> validate_required([:id, :name, :repo_slug])
    |> validate_format(:id, ~r/^[a-z0-9][a-z0-9-]*$/)
    |> validate_number(:weight, greater_than: 0)
    |> validate_inclusion(:research_exclusive, ~w(none project global))
  end
end
