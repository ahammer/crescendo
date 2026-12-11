defmodule CrescendoMaster.Repo do
  @moduledoc false
  use Ecto.Repo,
    otp_app: :crescendo_master,
    adapter: Ecto.Adapters.SQLite3

  @doc "Runs all pending Ecto migrations programmatically on Master startup."
  @spec migrate!() :: [integer()]
  def migrate! do
    path = Application.app_dir(:crescendo_master, "priv/repo/migrations")
    Ecto.Migrator.run(__MODULE__, path, :up, all: true)
  end
end
