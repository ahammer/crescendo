defmodule CrescendoMasterWeb.Router do
  @moduledoc """
  Strictly read-only public observability router (`:4280`).
  Every mutation method returns `405 Method Not Allowed`.
  """
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {CrescendoMasterWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  scope "/", CrescendoMasterWeb do
    get("/dashboard.css", StaticAssetController, :show)
    get("/favicon.png", StaticAssetController, :show)
    get("/vendor/phoenix_html/phoenix_html.js", StaticAssetController, :show)
    get("/vendor/phoenix/phoenix.js", StaticAssetController, :show)
    get("/vendor/phoenix_live_view/phoenix_live_view.js", StaticAssetController, :show)
  end

  scope "/", CrescendoMasterWeb do
    pipe_through(:browser)

    live("/", DashboardLive, :index)
    live("/work/:key", WorkItemLive, :show)
  end

  scope "/", CrescendoMasterWeb do
    get("/api/v1/state", ApiController, :state)
    get("/api/v1/fleet", ApiController, :fleet)
    get("/api/v1/work/:key", ApiController, :work_item)
    get("/api/v1/work/:key/transcript", ApiController, :transcript)

    match(:*, "/", ApiController, :method_not_allowed)
    match(:*, "/api/v1/state", ApiController, :method_not_allowed)
    match(:*, "/api/v1/fleet", ApiController, :method_not_allowed)
    match(:*, "/api/v1/work/:key", ApiController, :method_not_allowed)
    match(:*, "/api/v1/work/:key/transcript", ApiController, :method_not_allowed)
    match(:*, "/*path", ApiController, :not_found)
  end
end

defmodule CrescendoMasterWeb.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :crescendo_master

  @session_options [
    store: :cookie,
    key: "_crescendo_v2_key",
    signing_salt: "crescendo-v2-session"
  ]

  socket("/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false
  )

  plug(Plug.RequestId)
  plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Jason)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(CrescendoMasterWeb.Router)
end
