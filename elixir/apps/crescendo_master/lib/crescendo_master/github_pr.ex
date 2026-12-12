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

  @doc "Lists open pull requests (number, title, headRefName, url) for deduplication."
  @spec list_open_prs(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_open_prs(repo_slug, opts \\ []) when is_binary(repo_slug) do
    gh = Keyword.get(opts, :gh_command, "gh")
    limit = Keyword.get(opts, :limit, 30)

    args = [
      "pr",
      "list",
      "--repo",
      repo_slug,
      "--state",
      "open",
      "--limit",
      to_string(limit),
      "--json",
      "number,title,headRefName,url"
    ]

    run_gh_json(gh, args)
  end

  @doc "Creates a GitHub pull request and returns its URL and parsed metadata."
  @spec create_pr(String.t(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_pr(repo_slug, head_branch, title, opts \\ [])
      when is_binary(repo_slug) and is_binary(head_branch) and is_binary(title) do
    gh = Keyword.get(opts, :gh_command, "gh")
    base = Keyword.get(opts, :base, "main")
    body = Keyword.get(opts, :body, "")

    args = [
      "pr",
      "create",
      "--repo",
      repo_slug,
      "--base",
      base,
      "--head",
      head_branch,
      "--title",
      title,
      "--body",
      body
    ]

    case ProcessControl.run(gh, args, timeout_ms: 45_000, stdin: :null) do
      {:ok, {out, 0}} ->
        url = String.trim(out)

        case view_pr(repo_slug, head_branch, opts) do
          {:ok, pr} -> {:ok, pr}
          _ -> {:ok, %{"url" => url, "headRefName" => head_branch}}
        end

      {:ok, {out, code}} ->
        {:error, {:gh_pr_create_failed, code, String.slice(out, 0, 400)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Fetches the unified diff of a pull request for cross-provider code review."
  @spec pr_diff(String.t(), integer() | String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def pr_diff(repo_slug, pr_number, opts \\ []) when is_binary(repo_slug) do
    gh = Keyword.get(opts, :gh_command, "gh")

    case ProcessControl.run(gh, ["pr", "diff", to_string(pr_number), "--repo", repo_slug],
           timeout_ms: 30_000,
           retain_head_bytes: 512_000,
           stdin: :null
         ) do
      {:ok, {diff, 0}} -> {:ok, diff}
      {:ok, {out, code}} -> {:error, {:gh_pr_diff_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Posts a review / council / OS-matrix comment onto a GitHub PR."
  @spec post_comment(String.t(), integer() | String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def post_comment(repo_slug, pr_number, body, opts \\ []) when is_binary(repo_slug) and is_binary(body) do
    gh = Keyword.get(opts, :gh_command, "gh")

    case ProcessControl.run(gh, ["pr", "comment", to_string(pr_number), "--repo", repo_slug, "--body", body],
           timeout_ms: 30_000,
           stdin: :null
         ) do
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
    retries = Keyword.get(opts, :merge_retries, 3)
    retry_delay_ms = Keyword.get(opts, :merge_retry_delay_ms, 2_000)

    :global.trans({{__MODULE__, :merge, repo_slug}, self()}, fn ->
      do_merge_pr(gh, args, retries, retry_delay_ms)
    end)
  end

  defp do_merge_pr(gh, args, retries_left, delay_ms) do
    case ProcessControl.run(gh, args, timeout_ms: 45_000, stdin: :null) do
      {:ok, {_out, 0}} ->
        :ok

      {:ok, {out, code}} ->
        if retries_left > 0 and transient_merge_race?(out) do
          Process.sleep(delay_ms)
          do_merge_pr(gh, args, retries_left - 1, delay_ms)
        else
          {:error, {:gh_pr_merge_failed, code, String.slice(out, 0, 400)}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp transient_merge_race?(out) when is_binary(out) do
    String.contains?(out, "Base branch was modified") or
      String.contains?(out, "is not mergeable") or
      String.contains?(out, "Head branch was modified")
  end

  @doc "Closes an unmerged PR (e.g. retired or cycle-timed-out item) with an explanation comment and deletes its branch."
  @spec close_pr(String.t(), integer() | String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def close_pr(repo_slug, pr_number, comment, opts \\ []) when is_binary(repo_slug) and is_binary(comment) do
    gh = Keyword.get(opts, :gh_command, "gh")
    delete_branch? = Keyword.get(opts, :delete_branch, true)
    base_args = ["pr", "close", to_string(pr_number), "--repo", repo_slug, "--comment", comment]
    args = if delete_branch?, do: base_args ++ ["--delete-branch"], else: base_args

    case ProcessControl.run(gh, args, timeout_ms: 45_000, stdin: :null) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:gh_pr_close_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_gh_json(gh, args) do
    case ProcessControl.run(gh, args, timeout_ms: 30_000, stdin: :null) do
      {:ok, {out, 0}} -> Jason.decode(out)
      {:ok, {out, code}} -> {:error, {:gh_failed, code, String.slice(out, 0, 400)}}
      {:error, reason} -> {:error, reason}
    end
  end
end
