defmodule CrescendoMaster.Schema.CouncilSession do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "council_sessions" do
    field(:topic, :string)
    field(:trigger_reason, :string, default: "selective")
    field(:quorum_status, :string, default: "full")
    field(:chair_provider, :string)
    field(:chair_model, :string)
    field(:decision, :map, default: %{})
    field(:disagreement_summary, :string, default: "")

    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)
    has_many(:ballots, CrescendoMaster.Schema.CouncilBallot)
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(session, attrs) do
    session
    |> cast(attrs, [
      :work_item_id,
      :project_id,
      :topic,
      :trigger_reason,
      :quorum_status,
      :chair_provider,
      :chair_model,
      :decision,
      :disagreement_summary
    ])
    |> validate_required([:topic, :quorum_status, :chair_provider, :chair_model])
  end
end

defmodule CrescendoMaster.Schema.CouncilBallot do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "council_ballots" do
    field(:provider, :string)
    field(:model, :string)
    field(:status, :string)
    field(:opinion, :map, default: %{})
    field(:duration_ms, :integer, default: 0)
    field(:error_reason, :string)

    belongs_to(:council_session, CrescendoMaster.Schema.CouncilSession)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(ballot, attrs) do
    ballot
    |> cast(attrs, [:council_session_id, :provider, :model, :status, :opinion, :duration_ms, :error_reason])
    |> validate_required([:council_session_id, :provider, :model, :status])
  end
end
