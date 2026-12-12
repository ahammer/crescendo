defmodule CrescendoMaster.Schema.WorkItem do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(inbox triaging ready in_progress verifying done retired)
  @sources ~w(operator research retrospective followup)
  @complexities ~w(routine standard complex exceptional)
  @risks ~w(low normal high)
  @platforms ~w(any linux macos windows)

  schema "work_items" do
    field(:key, :string)
    field(:source, :string, default: "operator")
    field(:state, :string, default: "ready")
    field(:title, :string)
    field(:description, :string, default: "")
    field(:acceptance_criteria, :string, default: "")
    field(:workpad, :string, default: "")
    field(:complexity, :string)
    field(:risk, :string)
    field(:platform, :string, default: "any")
    field(:required_capabilities, {:array, :string}, default: [])
    field(:priority_score, :float, default: 3.0)
    field(:attempt_count, :integer, default: 0)
    field(:max_attempts, :integer, default: 3)
    field(:pr_number, :integer)
    field(:pr_url, :string)
    field(:pr_head_sha, :string)
    field(:branch_name, :string)
    field(:author_provider, :string)
    field(:author_model, :string)
    field(:author_family, :string)
    field(:retired_reason, :string)
    field(:category, :string)
    field(:metadata, :map, default: %{})

    belongs_to(:project, CrescendoMaster.Schema.Project, type: :string)
    belongs_to(:cycle, CrescendoMaster.Schema.Cycle)
    has_many(:scorecards, CrescendoMaster.Schema.Scorecard)
    has_many(:runs, CrescendoMaster.Schema.Run)
    has_many(:reviews, CrescendoMaster.Schema.Review)
    has_many(:council_sessions, CrescendoMaster.Schema.CouncilSession)
    has_many(:verification_matrices, CrescendoMaster.Schema.VerificationMatrix)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec valid_states() :: [String.t()]
  def valid_states, do: @states

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(item, attrs) do
    item
    |> cast(attrs, [
      :key,
      :project_id,
      :source,
      :state,
      :title,
      :description,
      :acceptance_criteria,
      :workpad,
      :complexity,
      :risk,
      :platform,
      :required_capabilities,
      :priority_score,
      :attempt_count,
      :max_attempts,
      :pr_number,
      :pr_url,
      :pr_head_sha,
      :branch_name,
      :author_provider,
      :author_model,
      :author_family,
      :retired_reason,
      :cycle_id,
      :category,
      :metadata
    ])
    |> validate_required([:key, :project_id, :title, :state, :source, :platform])
    |> validate_inclusion(:state, @states)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:platform, @platforms)
    |> validate_optional_inclusion(:complexity, @complexities)
    |> validate_optional_inclusion(:risk, @risks)
    |> unique_constraint(:key)
  end

  defp validate_optional_inclusion(cs, field, allowed) do
    if get_field(cs, field) == nil, do: cs, else: validate_inclusion(cs, field, allowed)
  end
end
