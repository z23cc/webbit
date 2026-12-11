///|
/// Authenticated escape-hatch HTTP route carrying both verification metadata
/// (`RawRouteDecl`) and an async streaming-capable handler.
pub struct RawRoute[Env] {
  decl : @core.RawRouteDecl
  handler : async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse
}

///|
pub fn[Env] RawRoute::new(
  verb : @spec.HttpMethod,
  path : String,
  reason~ : String,
  access~ : @spec.Access,
  handler~ : async (Env, @core.Principal?, HttpRequest, Map[String, String]) -> HttpResponse,
) -> RawRoute[Env] {
  { decl: @core.RawRouteDecl::new(verb, path, reason~, access~), handler, }
}
