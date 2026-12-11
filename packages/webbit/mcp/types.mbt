///|
/// Tool listing strategy for MCP `tools/list`.
/// - `Direct`: list every caller-visible MCP-bound operation directly.
/// - `Progressive(threshold~)`: when visible MCP tools exceed `threshold`,
///   expose only the 3 progressive meta-tools (`webbit_list_toolsets`,
///   `webbit_describe_op`, `webbit_call_op`), all scoped strictly to `mcp_index`.
#derive(Debug, Eq)
pub(all) enum ExposureMode {
  Direct
  Progressive(threshold~ : Int32)
}

///|
/// MCP server identity reported in `initialize`.
#derive(Debug, Eq)
pub struct ServerInfo {
  name : String
  version : String
}

///|
pub fn ServerInfo::new(
  name~ : String = "webbit-mcp",
  version~ : String = "0.1.0",
) -> ServerInfo {
  { name, version, }
}

///|
/// Default MCP protocol versions supported, ordered newest-first.
pub fn default_supported_versions() -> Array[String] {
  ["2025-11-25", "2025-06-18", "2025-03-26"]
}

///|
/// Configuration for `McpServer[Env]`.
pub struct McpConfig {
  server_info : ServerInfo
  exposure : ExposureMode
  allowed_origins : Array[String]
  allow_loopback_origins : Bool
  supported_versions : Array[String]
  deps : @core.RuntimeDeps
  max_stdio_frame_bytes : Int32
}

///|
pub fn McpConfig::new(
  server_info~ : ServerInfo = ServerInfo::new(),
  exposure~ : ExposureMode = Direct,
  allowed_origins~ : Array[String] = [],
  allow_loopback_origins~ : Bool = true,
  supported_versions~ : Array[String] = default_supported_versions(),
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  max_stdio_frame_bytes~ : Int32 = 1_048_576,
) -> McpConfig {
  {
    server_info,
    exposure,
    allowed_origins,
    allow_loopback_origins,
    supported_versions,
    deps,
    max_stdio_frame_bytes,
  }
}

///|
/// Validated non-null JSON-RPC 2.0 request identifier (string or exact integer).
#derive(Debug, Eq, Hash)
pub(all) enum JsonRpcId {
  Str(String)
  Int(Int64)
}

///|
pub fn JsonRpcId::to_json(self : JsonRpcId) -> Json {
  match self {
    Str(s) => Json::string(s)
    Int(n) => Json::number(n.to_double(), repr=n.to_string())
  }
}

///|
/// Result of dispatching a single JSON-RPC 2.0 message through `McpServer`.
#derive(Debug, Eq)
pub(all) enum McpDispatchOutcome {
  Response(Json)
  HttpBadRequest(Json)
  Accepted
  CancelRequested(JsonRpcId)
}

///|
/// Pure Sans-IO MCP server projecting an `App[Env]` over Streamable HTTP and STDIO.
pub struct McpServer[Env] {
  app : @core.App[Env]
  config : McpConfig
}

///|
pub fn[Env] McpServer::new(
  app : @core.App[Env],
  config~ : McpConfig = McpConfig::new(),
) -> McpServer[Env] {
  { app, config, }
}
