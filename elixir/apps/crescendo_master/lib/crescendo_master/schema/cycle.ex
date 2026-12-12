defmodule CrescendoMaster.Schema.Cycle do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(report_card executing completed timed_out)

  schema "cycles" do
    field(:cycle_number, :integer)
    field(:state, :string, default: "report_card")
    field(:target_batch_size, :integer, default: 9)
    field(:started_at, :utc_datetime_usec)
    field(:execution_started_at, :utc_datetime_usec)
    field(:deadline_at, :utc_datetime_usec)
    field(:closed_at, :utc_datetime_usec)
    field(:close_reason, :string)
    field(:metrics, :map, default: %{})

    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)
    has_one(:report_card, CrescendoMaster.Schema.ReportCard)
    has_many(:work_items, CrescendoMaster.Schema.WorkItem)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec valid_states() :: [String.t()]
  def valid_states, do: @states

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(cycle, attrs) do
    cycle
    |> cast(attrs, [
      :project_id,
      :cycle_number,
      :state,
      :target_batch_size,
      :started_at,
      :execution_started_at,
      :deadline_at,
      :closed_at,
      :close_reason,
      :metrics
    ])
    |> validate_required([:project_id, :cycle_number, :state, :started_at])
    |> validate_inclusion(:state, @states)
    |> unique_constraint([:project_id, :cycle_number])
  end
end

defmodule CrescendoMaster.Schema.ReportCard do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "report_cards" do
    field(:source_sha, :string)
    field(:published_sha, :string)
    field(:summary, :string, default: "")
    field(:ratings, :map, default: %{})
    field(:probe_results, :map, default: %{})
    field(:evidence_dir, :string)
    field(:markdown, :string, default: "")

    belongs_to(:cycle, CrescendoMaster.Schema.Cycle)
    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(card, attrs) do
    card
    |> cast(attrs, [
      :cycle_id,
      :project_id,
      :source_sha,
      :published_sha,
      :summary,
      :ratings,
      :probe_results,
      :evidence_dir,
      :markdown
    ])
    |> validate_required([:cycle_id, :project_id])
    |> unique_constraint(:cycle_id)
  end
end
