///|
priv enum RawRouteKind[Env] {
  Standard(
    async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse,
  )
  FormPost(
    (@core.Identity?, String) -> Bool,
    async (
      Env,
      @core.Principal?,
      HttpRequest,
      Map[String, String],
      Array[(String, String)],
    ) -> HttpResponse,
  )
}

///|
/// Authenticated escape-hatch HTTP route carrying both verification metadata
/// (`RawRouteDecl`) and an async streaming-capable handler.
pub struct RawRoute[Env] {
  decl : @core.RawRouteDecl
  priv kind : RawRouteKind[Env]
}

///|
pub fn[Env] RawRoute::new(
  verb : @spec.HttpMethod,
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  handler~ : async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse,
) -> RawRoute[Env] {
  {
    decl: @core.RawRouteDecl::new(verb, path, reason~, access~),
    kind: Standard(handler),
  }
}

///|
/// Dedicated zero-JS HTML `<form method="post">` route (`POST` only).
/// Enforces exact `Origin` in `trusted_origins`, rejects `Sec-Fetch-Site: cross-site`,
/// requires `Content-Type: application/x-www-form-urlencoded`, strictly parses form
/// pairs, and verifies a single session-bound `_csrf` field via `verify_csrf` BEFORE
/// invoking `handler` (without relaxing `X-CSRF-Token` header checks on JSON `Op`s).
pub fn[Env] RawRoute::form_post(
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  verify_csrf~ : (@core.Identity?, String) -> Bool,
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
    kind: FormPost(verify_csrf, handler),
  }
}
