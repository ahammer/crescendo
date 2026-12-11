defmodule CrescendoMaster.Schema.VerificationMatrix do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "verification_matrices" do
    field(:pr_head_sha, :string)
    field(:status, :string, default: "running")
    field(:target_platforms, {:array, :string}, default: [])

    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    has_many(:results, CrescendoMaster.Schema.VerificationResult, foreign_key: :matrix_id)
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(matrix, attrs) do
    matrix
    |> cast(attrs, [:work_item_id, :pr_head_sha, :status, :target_platforms])
    |> validate_required([:work_item_id, :pr_head_sha, :status])
  end
end

defmodule CrescendoMaster.Schema.VerificationResult do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "verification_results" do
    field(:platform, :string)
    field(:node_id, :string)
    field(:status, :string)
    field(:duration_ms, :integer, default: 0)
    field(:summary, :string, default: "")
    field(:artifacts, :map, default: %{})

    belongs_to(:matrix, CrescendoMaster.Schema.VerificationMatrix)
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(res, attrs) do
    res
    |> cast(attrs, [:matrix_id, :platform, :node_id, :status, :duration_ms, :summary, :artifacts])
    |> validate_required([:matrix_id, :platform, :status])
    |> validate_inclusion(:status, ~w(passed failed skipped_offline error))
  end
end

defmodule CrescendoMaster.Schema.Review do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "reviews" do
    field(:pr_head_sha, :string)
    field(:provider, :string)
    field(:model, :string)
    field(:family, :string)
    field(:distinct_family, :boolean, default: true)
    field(:verdict, :string)
    field(:summary, :string, default: "")
    field(:findings, :map, default: %{})
    field(:github_comment_id, :string)

    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(review, attrs) do
    review
    |> cast(attrs, [
      :work_item_id,
      :pr_head_sha,
      :provider,
      :model,
      :family,
      :distinct_family,
      :verdict,
      :summary,
      :findings,
      :github_comment_id
    ])
    |> validate_required([:work_item_id, :pr_head_sha, :provider, :model, :family, :verdict])
    |> validate_inclusion(:verdict, ~w(approve request_changes block))
  end
end

defmodule CrescendoMaster.Schema.QuotaSnapshot do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "quota_snapshots" do
    field(:pool_id, :string)
    field(:provider, :string)
    field(:plan, :string)
    field(:windows, :map, default: %{})
    field(:observed_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(snap, attrs) do
    snap
    |> cast(attrs, [:pool_id, :provider, :plan, :windows, :observed_at])
    |> validate_required([:pool_id, :provider, :observed_at])
  end
end
