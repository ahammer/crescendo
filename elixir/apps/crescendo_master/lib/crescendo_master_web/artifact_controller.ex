defmodule CrescendoMasterWeb.ArtifactController do
  @moduledoc """
  Strictly read-only controller serving 48h-retained node image artifacts (`GET /artifacts/:uid`).
  Validates expiry, project redaction, and strict containment within `<state_root>/artifacts`.
  """
  use Phoenix.Controller, formats: []

  alias CrescendoCore.Workspace
  alias CrescendoMaster.Board

  @doc "Streams the raw image bytes for a non-expired, non-redacted artifact."
  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"uid" => uid}) when is_binary(uid) do
    now = DateTime.utc_now()
    state_root = Application.get_env(:crescendo_master, :state_root, System.tmp_dir!())
    art_root = Path.join(state_root, "artifacts")

    with %{storage_path: rel, content_type: ct, expires_at: exp} = art <- Board.get_artifact_by_uid(uid),
         false <- redacted?(art),
         true <- DateTime.compare(exp, now) == :gt,
         {:ok, full_path} <- Workspace.validate_within_root(art_root, Path.join(art_root, rel)),
         {:ok, bytes} <- File.read(full_path) do
      conn
      |> put_resp_content_type(ct)
      |> put_resp_header("cache-control", "private, max-age=300")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(200, bytes)
    else
      _ ->
        send_resp(conn, 404, "not found")
    end
  end

  defp redacted?(%{project: %{redact: true}}), do: true
  defp redacted?(_), do: false
end
