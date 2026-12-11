defmodule CrescendoMaster.Schema.Scorecard do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  schema "scorecards" do
    field(:origin, :string)
    field(:impact, :integer, default: 3)
    field(:confidence, :integer, default: 3)
    field(:effort, :integer, default: 3)
    field(:alignment, :integer, default: 3)
    field(:composite_score, :float)
    field(:rationale, :string, default: "")
    field(:evidence_refs, {:array, :string}, default: [])

    belongs_to(:work_item, CrescendoMaster.Schema.WorkItem)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @spec compute_composite(map()) :: float()
  def compute_composite(attrs) do
    impact = to_num(attrs[:impact] || attrs["impact"], 3)
    confidence = to_num(attrs[:confidence] || attrs["confidence"], 3)
    alignment = to_num(attrs[:alignment] || attrs["alignment"], 3)
    effort = to_num(attrs[:effort] || attrs["effort"], 3)
    # Higher impact/confidence/alignment increases score; higher effort slightly tempers it (1..5 scale).
    raw = impact * 0.35 + alignment * 0.30 + confidence * 0.25 + (6 - effort) * 0.10
    Float.round(raw, 2)
  end

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(card, attrs) do
    card
    |> cast(attrs, [:work_item_id, :origin, :impact, :confidence, :effort, :alignment, :composite_score, :rationale, :evidence_refs])
    |> maybe_put_composite()
    |> validate_required([:work_item_id, :origin, :composite_score])
    |> validate_inclusion(:origin, ~w(triage council research delivery retrospective))
    |> validate_number(:impact, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
    |> validate_number(:confidence, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
    |> validate_number(:effort, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
    |> validate_number(:alignment, greater_than_or_equal_to: 1, less_than_or_equal_to: 5)
  end

  defp maybe_put_composite(cs) do
    if get_field(cs, :composite_score) != nil do
      cs
    else
      put_change(
        cs,
        :composite_score,
        compute_composite(%{
          impact: get_field(cs, :impact),
          confidence: get_field(cs, :confidence),
          effort: get_field(cs, :effort),
          alignment: get_field(cs, :alignment)
        })
      )
    end
  end

  defp to_num(v, _default) when is_integer(v) or is_float(v), do: v * 1.0
  defp to_num(_, default), do: default * 1.0
end
