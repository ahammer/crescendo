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
    get("/artifacts/:uid", ArtifactController, :show)
    get("/api/v1/state", ApiController, :state)
    get("/api/v1/fleet", ApiController, :fleet)
    get("/api/v1/artifacts", ApiController, :artifacts)
    get("/api/v1/progress", ApiController, :progress)
    get("/api/v1/work/:key", ApiController, :work_item)
    get("/api/v1/work/:key/transcript", ApiController, :transcript)

    match(:*, "/", ApiController, :method_not_allowed)
    match(:*, "/artifacts/:uid", ApiController, :method_not_allowed)
    match(:*, "/api/v1/state", ApiController, :method_not_allowed)
    match(:*, "/api/v1/fleet", ApiController, :fleet_method_not_allowed)
    match(:*, "/api/v1/artifacts", ApiController, :method_not_allowed)
    match(:*, "/api/v1/progress", ApiController, :method_not_allowed)
    match(:*, "/api/v1/work/:key", ApiController, :method_not_allowed)
    match(:*, "/api/v1/work/:key/transcript", ApiController, :method_not_allowed)
    match(:*, "/*path", ApiController, :not_found)
  end
end

defmodule CrescendoMasterWeb.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :crescendo_master

  alias CrescendoMasterWeb.{ApiController, Router}

  @parser_options Plug.Parsers.init(parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Jason)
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
  plug(:prepare_request)
  plug(Plug.Session, @session_options)
  plug(Router)

  defp prepare_request(%{method: "GET"} = conn, _opts), do: parse_and_normalize(conn)

  defp prepare_request(conn, _opts) do
    path = Enum.map(conn.path_info, &URI.decode/1)

    case Phoenix.Router.route_info(Router, conn.method, path, conn.host) do
      %{plug: ApiController, plug_opts: :fleet_method_not_allowed} -> conn
      _ -> parse_and_normalize(conn)
    end
  end

  defp parse_and_normalize(conn) do
    conn
    |> Plug.Parsers.call(@parser_options)
    |> Plug.Head.call([])
  end
end
