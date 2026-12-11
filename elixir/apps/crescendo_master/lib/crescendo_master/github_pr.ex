defmodule CrescendoMaster.GitHubPR do
  @moduledoc """
  Slim GitHub Pull Request delivery bridge for Crescendo v2.

  GitHub is used strictly for Git transport, PR diff review, compact review/council/matrix
  comments, and PR merging — NEVER for issue tracking, labels, or project boards.
  """

  alias CrescendoCore.Runtime.ProcessControl

  @doc "Fetches PR metadata (number, url, headRefOid, state, mergeable) for a PR number or branch."
  @spec view_pr(String.t(), String.t() | integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def view_pr(repo_slug, ref, opts \\ []) when is_binary(repo_slug) do
    gh = Keyword.get(opts, :gh_command, "gh")

    args = [
      "pr",
      "view",
      to_string(ref),
      "--repo",
      repo_slug,
      "--json",
      "number,url,state,headRefOid,headRefName,title,mergeable,isDraft"
    ]

    run_gh_json(gh, args)
  end

  @doc "Fetches the unified diff of a pull request for cross-provider code review."
  @spec pr_diff(String.t(), integer() | String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def pr_diff(repo_slug, pr_number, opts \\ []) when is_binary(repo_slug) do
    gh = Keyword.get(opts, :gh_command, "gh")

    case ProcessControl.run(gh, ["pr", "diff", to_string(pr_number), "--repo", repo_slug], timeout_ms: 30_000, output_limit: 512_000) do
      {:ok, {diff, 0}} -> {:ok, diff}
      {:ok, {out, code}} -> {:error, {:gh_pr_diff_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Posts a review / council / OS-matrix comment onto a GitHub PR."
  @spec post_comment(String.t(), integer() | String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def post_comment(repo_slug, pr_number, body, opts \\ []) when is_binary(repo_slug) and is_binary(body) do
    gh = Keyword.get(opts, :gh_command, "gh")

    case ProcessControl.run(gh, ["pr", "comment", to_string(pr_number), "--repo", repo_slug, "--body", body], timeout_ms: 30_000) do
      {:ok, {out, 0}} -> {:ok, String.trim(out)}
      {:ok, {out, code}} -> {:error, {:gh_pr_comment_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Merges an approved PR using squash merge by default and deletes the branch."
  @spec merge_pr(String.t(), integer() | String.t(), keyword()) :: :ok | {:error, term()}
  def merge_pr(repo_slug, pr_number, opts \\ []) when is_binary(repo_slug) do
    gh = Keyword.get(opts, :gh_command, "gh")
    method = Keyword.get(opts, :method, "--squash")
    args = ["pr", "merge", to_string(pr_number), "--repo", repo_slug, method, "--delete-branch"]

    case ProcessControl.run(gh, args, timeout_ms: 45_000) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:gh_pr_merge_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_gh_json(gh, args) do
    case ProcessControl.run(gh, args, timeout_ms: 30_000) do
      {:ok, {out, 0}} -> Jason.decode(out)
      {:ok, {out, code}} -> {:error, {:gh_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end
end
