defmodule CrescendoMaster.ReviewPolicy do
  @moduledoc """
  Tiered cross-provider PR review and auto-merge policy.

  - Low / normal risk: requires 1 distinct-family approval (e.g. AGY/Gemini author -> Claude or Codex reviewer).
  - High risk or complex/exceptional: requires dual independent reviews (e.g. Claude + Codex) with at least
    one distinct family and zero blocking verdicts.
  - Best-effort OS matrix: any `failed` OS blocks merge; `skipped_offline` never blocks merge.
  """

  alias CrescendoMaster.Routing.{Catalog, Resolver}
  alias CrescendoMaster.Schema.{Project, Review, VerificationMatrix, WorkItem}

  @doc "Determines how many independent reviewers are required for a work item."
  @spec required_reviewers(WorkItem.t()) :: 1 | 2
  def required_reviewers(%WorkItem{risk: "high"}), do: 2
  def required_reviewers(%WorkItem{complexity: c}) when c in ["complex", "exceptional"], do: 2
  def required_reviewers(%WorkItem{}), do: 1

  @doc "Selects ordered distinct-family reviewer routes for a work item."
  @spec plan_reviewers(WorkItem.t(), keyword()) :: {:ok, [Resolver.decision()]} | {:wait, String.t()}
  def plan_reviewers(%WorkItem{} = item, opts \\ []) do
    opts = Keyword.put_new(opts, :frontier_enabled, true)
    count = required_reviewers(item)
    author_family = Catalog.family_of(item.author_model, item.author_provider)
    profile = %{"complexity" => item.complexity || "standard", "risk" => item.risk || "normal"}

    first_opts = Keyword.merge(opts, previous_family: author_family, exclude_families: [author_family])

    case Resolver.resolve(profile, :reviewer, {item.key, :review_1}, first_opts) do
      {:ok, first} ->
        if count == 1 do
          {:ok, [first]}
        else
          second_opts = Keyword.merge(opts, previous_family: first.family, exclude_families: [first.family])

          case Resolver.resolve(profile, :reviewer, {item.key, :review_2}, second_opts) do
            {:ok, second} -> {:ok, [first, second]}
            {:wait, _} -> {:ok, [first]}
          end
        end

      {:wait, _reason} ->
        # Fallback: allow any available reviewer pool if all distinct-family pools are paused.
        case Resolver.resolve(profile, :reviewer, {item.key, :review_fallback}, opts) do
          {:ok, fallback} -> {:ok, [fallback]}
          {:wait, reason} -> {:wait, reason}
        end
    end
  end

  @doc """
  Evaluates whether a PR is eligible to auto-merge based on:
  1. Project `autopilot_merge` enabled
  2. Best-effort OS verification matrix (0 failed platforms)
  3. Tiered cross-provider review approvals matching `pr_head_sha`
  """
  @spec evaluate_merge_gate(Project.t(), WorkItem.t(), [Review.t()], VerificationMatrix.t() | nil, keyword()) ::
          {:allow_merge, map()} | {:request_changes, [String.t()]} | {:hold, String.t()}
  def evaluate_merge_gate(%Project{} = project, %WorkItem{} = item, reviews, matrix, opts \\ []) do
    sha = item.pr_head_sha
    matching_reviews = latest_reviews_for_sha(reviews, sha)
    required = required_reviewers(item)
    author_family_atom = Catalog.family_of(item.author_model, item.author_provider)
    author_family = Atom.to_string(author_family_atom)
    pool_states = Keyword.get(opts, :pool_states)
    distinct_available? = distinct_reviewer_available?(author_family_atom, pool_states)
    effective_required = effective_required_reviewers(required, pool_states)
    approvals = Enum.filter(matching_reviews, &(&1.verdict == "approve"))
    has_distinct_approval? = Enum.any?(approvals, &(&1.family != author_family))

    blockers = review_blockers(matching_reviews) ++ matrix_failures(matrix)

    cond do
      blockers != [] ->
        {:request_changes, blockers}

      not project.autopilot_merge ->
        {:hold, "project autopilot_merge is disabled; awaiting operator merge"}

      length(approvals) < effective_required ->
        {:hold, "awaiting #{effective_required - length(approvals)} more review(s) on #{sha}"}

      distinct_available? and not has_distinct_approval? ->
        {:hold, "awaiting at least one distinct-family approval (author family: #{author_family})"}

      true ->
        {:allow_merge,
         %{
           required_reviews: effective_required,
           approvals: length(approvals),
           same_family_fallback: not has_distinct_approval?,
           degraded_review_quorum: effective_required < required,
           skipped_platforms: skipped_platforms(matrix)
         }}
    end
  end

  defp effective_required_reviewers(required, nil), do: required

  defp effective_required_reviewers(required, pool_states) when is_map(pool_states) do
    available_families =
      Catalog.pools_for_role(:reviewer)
      |> Enum.reduce(MapSet.new(), fn pool_id, acc ->
        case Catalog.route_for(2, pool_id) do
          {:ok, spec} ->
            if Map.get(pool_states, pool_id, :ok) in [:ok, :soft_limit],
              do: MapSet.put(acc, spec.family),
              else: acc

          _ ->
            acc
        end
      end)
      |> MapSet.size()

    if available_families > 0, do: min(required, available_families), else: required
  end

  defp distinct_reviewer_available?(_author_family, nil), do: true

  defp distinct_reviewer_available?(author_family, pool_states) when is_map(pool_states) do
    Catalog.pools_for_role(:reviewer)
    |> Enum.any?(fn pool_id ->
      case Catalog.route_for(2, pool_id) do
        {:ok, spec} ->
          spec.family != author_family and Map.get(pool_states, pool_id, :ok) in [:ok, :soft_limit]

        _ ->
          false
      end
    end)
  end

  defp latest_reviews_for_sha(reviews, sha) do
    reviews
    |> Enum.filter(&(&1.pr_head_sha == sha))
    |> Enum.reduce(%{}, fn r, acc -> Map.put(acc, {r.provider, r.family}, r) end)
    |> Map.values()
  end

  defp review_blockers(reviews) do
    for %Review{verdict: v, provider: p, summary: s} <- reviews, v in ["request_changes", "block"] do
      "#{p} review #{v}: #{s}"
    end
  end

  defp matrix_failures(nil), do: []

  defp matrix_failures(%VerificationMatrix{results: results}) when is_list(results) do
    for %{status: s, platform: os, summary: sum} <- results, s in ["failed", "error"] do
      "#{os} verification #{s}: #{sum}"
    end
  end

  defp matrix_failures(_), do: []

  defp skipped_platforms(%VerificationMatrix{results: results}) when is_list(results) do
    for %{status: "skipped_offline", platform: os} <- results, do: os
  end

  defp skipped_platforms(_), do: []
end
