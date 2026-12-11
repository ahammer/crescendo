defmodule CrescendoMaster.Schema.WorkItemDependency do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "work_item_dependencies" do
    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    belongs_to(:depends_on, CrescendoMaster.Schema.WorkItem)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(dep, attrs) do
    dep
    |> cast(attrs, [:work_item_id, :depends_on_id])
    |> validate_required([:work_item_id, :depends_on_id])
    |> unique_constraint([:work_item_id, :depends_on_id])
  end
end
