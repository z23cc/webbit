///|
priv struct FormPostSpec[Env] {
  verify_csrf : (@core.Identity?, HttpRequest, String) -> Bool
  handler : async (
    Env,
    @core.Principal?,
    HttpRequest,
    Map[String, String],
    Array[(String, String)],
  ) -> HttpResponse
}

///|
/// Authenticated escape-hatch HTTP route carrying both verification metadata
/// (`RawRouteDecl`) and an async streaming-capable handler.
///
/// For `RawRoute::form_post`, the public `handler` field is a fail-closed CSRF
/// rejection stub so calling `route.handler` directly can never bypass the
/// `Router`'s `Origin` + `Sec-Fetch-Site` + session-bound `_csrf` gate.
pub struct RawRoute[Env] {
  decl : @core.RawRouteDecl
  handler : async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse
  priv form_post : FormPostSpec[Env]?
}

///|
/// Register a general authenticated non-Op HTTP route (e.g. SSE stream, static
/// asset, or HTML page) with a mandatory `reason` checked by `Router::verify`.
pub fn[Env] RawRoute::new(
  verb : @spec.HttpMethod,
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  handler~ : async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse,
) -> RawRoute[Env] {
  {
    decl: @core.RawRouteDecl::new(verb, path, reason~, access~),
    handler,
    form_post: None,
  }
}

///|
/// Dedicated zero-JS HTML `<form method="post">` route (`POST` only).
/// Enforces exact `Origin` in `trusted_origins`, rejects `Sec-Fetch-Site: cross-site`,
/// checks `Access` scopes before body parsing, requires
/// `Content-Type: application/x-www-form-urlencoded`, strictly parses form pairs,
/// and verifies a single session-bound `_csrf` field via
/// `verify_csrf(identity, req, token)` BEFORE constructing a cookie `Principal`
/// or invoking `handler` (without relaxing `X-CSRF-Token` header checks on JSON `Op`s).
pub fn[Env] RawRoute::form_post(
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  verify_csrf~ : (@core.Identity?, HttpRequest, String) -> Bool,
  handler~ : async (
    Env,
    @core.Principal?,
    HttpRequest,
    Map[String, String],
    Array[(String, String)],
  ) -> HttpResponse,
) -> RawRoute[Env] {
  {
    decl: @core.RawRouteDecl::new(Post, path, reason~, access~),
    handler: (_env, _principal, _req, _params) => {
      HttpResponse::problem(
        @spec.Fault::forbidden(
          "form_post routes must be dispatched through Router to enforce CSRF verification",
          code="auth.csrf_failed",
        ),
      )
    },
    form_post: Some({ verify_csrf, handler, }),
  }
}
