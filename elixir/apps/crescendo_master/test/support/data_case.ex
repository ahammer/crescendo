defmodule CrescendoMaster.DataCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      alias CrescendoMaster.Repo
      import Ecto.Query
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(CrescendoMaster.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end
end
