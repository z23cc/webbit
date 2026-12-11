///|
/// Render a full HTML5 document (`<!DOCTYPE html>...`) with escaped `<title>`.
pub fn render_document(
  title~ : String,
  body : Html,
  head_extra~ : Array[Html] = [],
  lang~ : String = "en",
) -> Html {
  let head_children : Array[Html] = [
    el("meta", attrs=[("charset", "utf-8")]),
    el("meta", attrs=[
      ("name", "viewport"),
      ("content", "width=device-width, initial-scale=1"),
    ]),
    el("title", children=[text(title)]),
  ]
  for node in head_extra {
    head_children.push(node)
  }
  fragment([
    raw_trusted("<!DOCTYPE html>"),
    el("html", attrs=[("lang", lang)], children=[
      el("head", children=head_children),
      el("body", children=[body]),
    ]),
  ])
}

///|
/// Register a `GET` SSR HTML page as a `RawRoute[Env]` (never pollutes `/mcp`,
/// `/openapi.json`, or `/llms.txt` tool lists). Automatically sets
/// `Cache-Control: private, no-store` and `Vary: Authorization, Cookie` whenever
/// the route requires authentication or receives an authenticated principal.
pub fn[Env] page_route(
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  render~ : async (
    Env,
    @core.Principal?,
    @http.HttpRequest,
    Map[String, String],
  ) -> Html,
) -> @http.RawRoute[Env] {
  @http.RawRoute::new(Get, path, reason~, access~, handler=async fn(
    env,
    principal,
    req,
    path_params,
  ) {
    let html = render(env, principal, req, path_params)
    let headers : Array[(String, String)] = match (access, principal) {
      (Authenticated(_), _) | (_, Some(_)) =>
        [
          ("cache-control", "private, no-store"),
          ("vary", "Authorization, Cookie"),
        ]
      _ => [("vary", "Authorization, Cookie")]
    }
    @http.HttpResponse::html(200, html.render(), headers~)
  })
}

///|
/// Register a zero-JS `POST` form action handler as a `RawRoute::form_post`.
/// Enforces exact trusted `Origin`, rejects `Sec-Fetch-Site: cross-site`,
/// requires `application/x-www-form-urlencoded`, and verifies session-bound
/// `_csrf` before invoking `handle`.
pub fn[Env] form_action_route(
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  verify_csrf~ : (@core.Identity?, @http.HttpRequest, String) -> Bool,
  handle~ : async (
    Env,
    @core.Principal?,
    @http.HttpRequest,
    Map[String, String],
    Array[(String, String)],
  ) -> @http.HttpResponse,
) -> @http.RawRoute[Env] {
  @http.RawRoute::form_post(
    path,
    reason~,
    access~,
    verify_csrf~,
    handler=handle,
  )
}
