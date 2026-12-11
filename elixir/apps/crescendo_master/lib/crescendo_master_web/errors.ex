defmodule CrescendoMasterWeb.ErrorHTML do
  @moduledoc false
  @spec render(String.t(), map()) :: String.t()
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule CrescendoMasterWeb.ErrorJSON do
  @moduledoc false
  @spec render(String.t(), map()) :: map()
  def render(template, _assigns), do: %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
end
