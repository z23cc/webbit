///|
fn jsonrpc_ok(id : JsonRpcId, result : Json) -> Json {
  let obj : Map[String, Json] = Map([])
  obj["jsonrpc"] = Json::string("2.0")
  obj["id"] = id.to_json()
  obj["result"] = result
  Json::object(obj)
}

///|
fn jsonrpc_err(
  id : JsonRpcId?,
  code : Int32,
  message : String,
  data? : Json,
) -> Json {
  let err_obj : Map[String, Json] = Map([])
  err_obj["code"] = Json::number(code.to_double())
  err_obj["message"] = Json::string(message)
  if data is Some(d) {
    err_obj["data"] = d
  }
  let obj : Map[String, Json] = Map([])
  obj["jsonrpc"] = Json::string("2.0")
  if id is Some(i) {
    obj["id"] = i.to_json()
  }
  obj["error"] = Json::object(err_obj)
  Json::object(obj)
}

///|
fn parse_exact_int64_from_decimal(raw : String) -> Int64? {
  let chars = raw.to_array()
  if chars.length() == 0 {
    return None
  }
  let mut idx = 0
  let negative = if chars[0] == '-' {
    idx = 1
    true
  } else {
    false
  }
  if idx >= chars.length() {
    return None
  }

  let int_digits : Array[Int32] = []
  while idx < chars.length() && chars[idx] >= '0' && chars[idx] <= '9' {
    int_digits.push(chars[idx].to_int() - '0'.to_int())
    idx += 1
  }
  if int_digits.length() == 0 {
    return None
  }

  let frac_digits : Array[Int32] = []
  if idx < chars.length() && chars[idx] == '.' {
    idx += 1
    while idx < chars.length() && chars[idx] >= '0' && chars[idx] <= '9' {
      frac_digits.push(chars[idx].to_int() - '0'.to_int())
      idx += 1
    }
    if frac_digits.length() == 0 {
      return None
    }
  }

  let mut exp_val = 0
  if idx < chars.length() && (chars[idx] == 'e' || chars[idx] == 'E') {
    idx += 1
    let mut exp_neg = false
    if idx < chars.length() && (chars[idx] == '+' || chars[idx] == '-') {
      exp_neg = chars[idx] == '-'
      idx += 1
    }
    let mut has_exp_digit = false
    let mut mag = 0
    while idx < chars.length() && chars[idx] >= '0' && chars[idx] <= '9' {
      has_exp_digit = true
      if mag < 1000 {
        mag = mag * 10 + (chars[idx].to_int() - '0'.to_int())
      }
      idx += 1
    }
    if !has_exp_digit {
      return None
    }
    exp_val = if exp_neg { -mag } else { mag }
  }
  if idx != chars.length() {
    return None
  }

  let all_digits : Array[Int32] = []
  for d in int_digits {
    all_digits.push(d)
  }
  for d in frac_digits {
    all_digits.push(d)
  }
  let decimal_pos = int_digits.length() + exp_val

  if decimal_pos < all_digits.length() {
    let check_start = if decimal_pos > 0 { decimal_pos } else { 0 }
    for i = check_start; i < all_digits.length(); i = i + 1 {
      if all_digits[i] != 0 {
        return None
      }
    }
  }

  if decimal_pos <= 0 {
    return Some(0L)
  }

  // Accumulate as negative Int64 so Int64::min_value (-9223372036854775808) fits cleanly.
  let min_val : Int64 = -9223372036854775807L - 1L
  let limit : Int64 = if negative { min_val } else { -9223372036854775807L }
  let mult_limit = limit / 10L
  let mut acc : Int64 = 0L
  for i = 0; i < decimal_pos; i = i + 1 {
    let d : Int64 = if i < all_digits.length() {
      all_digits[i].to_int64()
    } else {
      0L
    }
    if acc < mult_limit {
      return None
    }
    acc = acc * 10L
    if acc < limit + d {
      return None
    }
    acc = acc - d
  }
  if negative {
    Some(acc)
  } else {
    Some(-acc)
  }
}

///|
fn parse_rpc_id(raw : Json) -> JsonRpcId? {
  match raw {
    String(s) => Some(Str(s))
    Number(n, repr~) =>
      match repr {
        Some(text) =>
          match parse_exact_int64_from_decimal(text) {
            Some(v) => Some(Int(v))
            None => None
          }
        None => {
          if n.is_nan() || n.is_inf() || n.trunc() != n {
            return None
          }
          if n < -9007199254740992.0 || n > 9007199254740992.0 {
            return None
          }
          Some(Int(n.to_int64()))
        }
      }
    _ => None
  }
}

///|
/// Independent `structuredContent` schema for `op`, projected by the same
/// `McpOutputMode` that `tool_ok_result` uses.
fn mcp_output_schema(op : @core.OpMeta) -> (Json, @core.McpOutputMode) {
  let mode = @core.McpOutputMode::of_output_schema(op.output_schema)
  let business = op.output_schema
  let schema = match mode {
    Object => business
    Value => fixed_object_schema([("value", business)])
  }
  (schema, mode)
}

///|
fn output_mode_meta(
  mode : @core.McpOutputMode,
  replay? : @core.ReplayInfo,
) -> Json {
  let fields = Map([("webbit_output_mode", Json::string(mode.label()))])
  if replay is Some(info) {
    fields["webbit_replay"] = info.to_json(include_guidance=false)
  }
  Json::object(fields)
}

///|
fn tool_descriptor_json(
  op : @core.OpMeta,
  deps : @core.RuntimeDeps,
  principal : @core.Principal?,
) -> Json? {
  guard op.mcp is Some(mcp) else { return None }
  let tool_name = mcp.resolved_name(op.name)
  let ann : Map[String, Json] = Map([])
  ann["title"] = Json::string(mcp.title.unwrap_or(op.name))
  ann["readOnlyHint"] = Json::boolean(op.effect == ReadOnly)
  ann["destructiveHint"] = Json::boolean(op.effect == Destructive)
  ann["idempotentHint"] = Json::boolean(op.idempotent)
  ann["openWorldHint"] = Json::boolean(false)

  let (output_schema, mode) = mcp_output_schema(op)
  let obj : Map[String, Json] = Map([])
  obj["name"] = Json::string(tool_name)
  let replay = op.replay_info(deps, principal, "params._meta.idempotencyKey")
  obj["description"] = Json::string(
    match replay {
      Some(info) => "\{op.summary}\n\{info.guidance}"
      None => op.summary
    },
  )
  obj["inputSchema"] = op.input_schema
  obj["outputSchema"] = output_schema
  obj["annotations"] = Json::object(ann)
  obj["_meta"] = output_mode_meta(mode, replay?)
  Some(Json::object(obj))
}

///|
fn fixed_object_schema(properties : Array[(String, Json)]) -> Json {
  Json::object(
    Map([
      ("type", Json::string("object")),
      ("properties", Json::object(Map::from_array(properties))),
      ("required", Json::array(properties.map(p => Json::string(p.0)))),
      ("additionalProperties", Json::boolean(false)),
    ]),
  )
}

///|
#derive(Eq, ToJson, FromJson)
priv enum DescribeDetail {
  Full
  Call
  Summary
}

///|
priv struct DescribeArgs {
  toolset : String?
  tool_name : String?
  detail : DescribeDetail
}

///|
let describe_args : @schema.Schema[DescribeArgs] = @schema.object(b => {
  let toolset = b.opt("toolset", @schema.string(), a => a.toolset)
  let tool_name = b.opt("tool_name", @schema.string(), a => a.tool_name)
  let detail = b.req_default(
    "detail",
    @schema.enum_str([("full", Full), ("call", Call), ("summary", Summary)]),
    Full,
    a => a.detail,
  )
  r => {
    toolset: r.get(toolset),
    tool_name: r.get(tool_name),
    detail: r.get(detail),
  }
})

///|
fn progressive_meta_tool_descriptors() -> Array[Json] {
  let empty_obj_schema = Json::object(
    Map([
      ("type", Json::string("object")),
      ("properties", Json::object(Map([]))),
      ("additionalProperties", Json::boolean(false)),
    ]),
  )

  let list_toolsets = Json::object(
    Map([
      ("name", Json::string("webbit_list_toolsets")),
      ("description", Json::string("List visible toolsets.")),
      ("inputSchema", empty_obj_schema),
      (
        "outputSchema",
        fixed_object_schema([
          (
            "toolsets",
            Json::object(
              Map([
                ("type", Json::string("array")),
                ("items", Json::object(Map([("type", Json::string("string"))]))),
              ]),
            ),
          ),
        ]),
      ),
      ("_meta", output_mode_meta(Object)),
      (
        "annotations",
        Json::object(
          Map([
            ("readOnlyHint", Json::boolean(true)),
            ("destructiveHint", Json::boolean(false)),
            ("idempotentHint", Json::boolean(true)),
            ("openWorldHint", Json::boolean(false)),
          ]),
        ),
      ),
    ]),
  )

  let describe_op = Json::object(
    Map([
      ("name", Json::string("webbit_describe_op")),
      (
        "description",
        Json::string(
          "Use summary to shortlist, call for inputs, effects and replay, full to include outputs and faults.",
        ),
      ),
      ("inputSchema", describe_args.json_schema()),
      (
        "outputSchema",
        fixed_object_schema([
          (
            "operations",
            Json::object(
              Map([
                ("type", Json::string("array")),
                ("items", Json::object(Map([("type", Json::string("object"))]))),
              ]),
            ),
          ),
        ]),
      ),
      ("_meta", output_mode_meta(Object)),
      (
        "annotations",
        Json::object(
          Map([
            ("readOnlyHint", Json::boolean(true)),
            ("destructiveHint", Json::boolean(false)),
            ("idempotentHint", Json::boolean(true)),
            ("openWorldHint", Json::boolean(false)),
          ]),
        ),
      ),
    ]),
  )

  let call_op = Json::object(
    Map([
      ("name", Json::string("webbit_call_op")),
      (
        "description",
        Json::string(
          "Invoke a tool. Check replay before writing. Send the replay key at JSON-RPC params.arguments.idempotency_key beside tool_name.",
        ),
      ),
      (
        "inputSchema",
        Json::object(
          Map([
            ("type", Json::string("object")),
            (
              "properties",
              Json::object(
                Map([
                  (
                    "tool_name",
                    Json::object(
                      Map([
                        ("type", Json::string("string")),
                        ("minLength", Json::number(1.0)),
                      ]),
                    ),
                  ),
                  (
                    "arguments",
                    Json::object(Map([("type", Json::string("object"))])),
                  ),
                  (
                    "idempotency_key",
                    Json::object(
                      Map([
                        ("type", Json::string("string")),
                        ("minLength", Json::number(1.0)),
                      ]),
                    ),
                  ),
                ]),
              ),
            ),
            ("required", Json::array([Json::string("tool_name")])),
            ("additionalProperties", Json::boolean(false)),
          ]),
        ),
      ),
      // The exact shape and read mode of each target come from webbit_describe_op.
      ("outputSchema", Json::object(Map([("type", Json::string("object"))]))),
      (
        "annotations",
        Json::object(
          Map([
            ("readOnlyHint", Json::boolean(false)),
            ("destructiveHint", Json::boolean(true)),
            ("idempotentHint", Json::boolean(false)),
            ("openWorldHint", Json::boolean(false)),
          ]),
        ),
      ),
    ]),
  )

  [list_toolsets, describe_op, call_op]
}

///|
fn tool_ok_result(payload : Json, mode : @core.McpOutputMode) -> Json {
  let structured = match mode {
    Object => payload
    Value => Json::object(Map([("value", payload)]))
  }
  let text_block = Json::object(
    Map([
      ("type", Json::string("text")),
      ("text", Json::string(payload.stringify())),
    ]),
  )
  Json::object(
    Map([
      ("content", Json::array([text_block])),
      ("structuredContent", structured),
      ("isError", Json::boolean(false)),
    ]),
  )
}

///|
fn tool_fault_result(fault : @spec.Fault) -> Json {
  let fault_json = fault.to_json()
  let text_block = Json::object(
    Map([
      ("type", Json::string("text")),
      ("text", Json::string(fault_json.stringify())),
    ]),
  )
  Json::object(
    Map([
      ("content", Json::array([text_block])),
      ("isError", Json::boolean(true)),
      ("_meta", Json::object(Map([("webbit_fault", fault_json)]))),
    ]),
  )
}

///|
fn extract_meta_replay_key(
  params : Map[String, Json],
  header_replay_key : String?,
) -> Result[String?, String] {
  let meta_key : String? = match params.get("_meta") {
    None => None
    Some(Object(meta_map)) =>
      match meta_map.get("idempotencyKey") {
        None => None
        Some(String(s)) => {
          let trimmed = s.trim().to_owned()
          if trimmed == "" {
            return Err("_meta.idempotencyKey must be a non-empty string")
          }
          Some(trimmed)
        }
        Some(_) => return Err("_meta.idempotencyKey must be a string")
      }
    Some(_) => return Err("params._meta must be a JSON object")
  }
  match (meta_key, header_replay_key) {
    (Some(mk), Some(hk)) =>
      if mk == hk {
        Ok(Some(mk))
      } else {
        Err("conflicting Idempotency-Key header and _meta.idempotencyKey")
      }
    (Some(mk), None) => Ok(Some(mk))
    (None, Some(hk)) => Ok(Some(hk))
    (None, None) => Ok(None)
  }
}

///|
fn[Env] McpServer::negotiate_version(
  self : McpServer[Env],
  client_version : String,
) -> String {
  if self.config.supported_versions.contains(client_version) {
    client_version
  } else if self.config.supported_versions.length() > 0 {
    self.config.supported_versions[0]
  } else {
    "2025-11-25"
  }
}

///|
fn[Env] McpServer::is_progressive_active(
  self : McpServer[Env],
  principal : @core.Principal?,
) -> Bool {
  match self.config.exposure {
    Direct => false
    Progressive(threshold~) => self.app.mcp_tool_count(principal?) > threshold
  }
}

///|
fn[Env] McpServer::handle_initialize(
  self : McpServer[Env],
  id : JsonRpcId,
  params : Json?,
) -> McpDispatchOutcome {
  guard params is Some(Object(m)) else {
    return Response(
      jsonrpc_err(
        Some(id),
        -32602,
        "initialize requires an object params payload",
      ),
    )
  }
  let client_version = match m.get("protocolVersion") {
    Some(String(v)) => {
      let trimmed = v.trim().to_owned()
      if trimmed == "" {
        return Response(
          jsonrpc_err(
            Some(id),
            -32602,
            "initialize requires a non-empty string params.protocolVersion",
          ),
        )
      }
      trimmed
    }
    _ =>
      return Response(
        jsonrpc_err(
          Some(id),
          -32602,
          "initialize requires a non-empty string params.protocolVersion",
        ),
      )
  }
  guard m.get("capabilities") is Some(Object(_)) else {
    return Response(
      jsonrpc_err(
        Some(id),
        -32602,
        "initialize requires an object params.capabilities",
      ),
    )
  }
  guard m.get("clientInfo") is Some(Object(ci)) else {
    return Response(
      jsonrpc_err(
        Some(id),
        -32602,
        "initialize requires an object params.clientInfo",
      ),
    )
  }
  match (ci.get("name"), ci.get("version")) {
    (Some(String(n)), Some(String(_))) if n.trim().to_owned() != "" => ()
    _ =>
      return Response(
        jsonrpc_err(
          Some(id),
          -32602,
          "initialize params.clientInfo requires non-empty string name and string version",
        ),
      )
  }
  let negotiated = self.negotiate_version(client_version)
  let result = Json::object(
    Map([
      ("protocolVersion", Json::string(negotiated)),
      (
        "capabilities",
        Json::object(
          Map([
            (
              "tools",
              Json::object(Map([("listChanged", Json::boolean(false))])),
            ),
          ]),
        ),
      ),
      (
        "serverInfo",
        Json::object(
          Map([
            ("name", Json::string(self.config.server_info.name)),
            ("version", Json::string(self.config.server_info.version)),
          ]),
        ),
      ),
    ]),
  )
  Response(jsonrpc_ok(id, result))
}

///|
fn[Env] McpServer::handle_tools_list(
  self : McpServer[Env],
  id : JsonRpcId,
  params : Json?,
  principal : @core.Principal?,
  deps : @core.RuntimeDeps,
) -> McpDispatchOutcome {
  match params {
    None => ()
    Some(Object(pm)) =>
      match pm.get("cursor") {
        None | Some(String(_)) => ()
        Some(_) =>
          return Response(
            jsonrpc_err(
              Some(id),
              -32602,
              "tools/list params.cursor must be a string",
            ),
          )
      }
    Some(_) =>
      return Response(
        jsonrpc_err(
          Some(id),
          -32602,
          "tools/list params must be an object when provided",
        ),
      )
  }
  let tools : Array[Json] = if self.is_progressive_active(principal) {
    progressive_meta_tool_descriptors()
  } else {
    let out : Array[Json] = []
    for op in self.app.discover(principal?, mcp_only=true) {
      if tool_descriptor_json(op, deps, principal) is Some(desc) {
        out.push(desc)
      }
    }
    out
  }
  Response(jsonrpc_ok(id, Json::object(Map([("tools", Json::array(tools))]))))
}

///|
fn[Env] McpServer::handle_progressive_describe(
  self : McpServer[Env],
  args : Map[String, Json],
  principal : @core.Principal?,
  deps : @core.RuntimeDeps,
) -> Result[Json, @spec.Fault] {
  // Preserve the meta-tools' first unknown key diagnostic before decoding fields.
  for k, _ in args {
    if !describe_args.has_scalar_property(k) {
      return Err(
        @spec.Fault::validation([
          {
            pointer: @schema.join_pointer("", k),
            code: "object.unknown_key",
            message: "unknown property '\{k}'",
          },
        ]),
      )
    }
  }
  let filters = match describe_args.decode(Json::object(args)) {
    Ok(v) => v
    Err(errors) => return Err(@spec.Fault::validation(errors))
  }
  let visible = self.app.discover(
    toolset?=filters.toolset,
    principal?,
    mcp_only=true,
  )
  let ops_json : Array[Json] = []
  for op in visible {
    guard op.mcp is Some(mcp) else { continue }
    let resolved = mcp.resolved_name(op.name)
    if filters.tool_name is Some(target) && resolved != target {
      continue
    }
    let effect_str = match op.effect {
      ReadOnly => "read_only"
      Mutating => "mutating"
      Destructive => "destructive"
    }
    let descriptor = Map([("tool_name", Json::string(resolved))])
    if filters.detail != Summary {
      descriptor["op_name"] = Json::string(op.name)
    }
    descriptor["toolset"] = Json::string(op.toolset)
    descriptor["summary"] = Json::string(op.summary)
    descriptor["effect"] = Json::string(effect_str)
    if filters.detail != Summary {
      descriptor["idempotent"] = Json::boolean(op.idempotent)
      descriptor["input_schema"] = op.input_schema
      let (output_schema, mode) = mcp_output_schema(op)
      if filters.detail == Full {
        descriptor["output_schema"] = output_schema
        descriptor["fault_catalog"] = Json::array(
          op.fault_catalog.map(f => f.to_json()),
        )
      }
      descriptor["_meta"] = output_mode_meta(mode)
      if op.replay_info(deps, principal, "arguments.idempotency_key")
        is Some(info) {
        let replay = info.to_json()
        if info.available && replay is Object(fields) {
          fields["guidance"] = Json::string(
            "\{info.guidance} In JSON-RPC tools/call for webbit_call_op, put it at params.arguments.idempotency_key beside tool_name.",
          )
        }
        descriptor["replay"] = replay
      }
    }
    ops_json.push(Json::object(descriptor))
  }
  Ok(Json::object(Map([("operations", Json::array(ops_json))])))
}

///|
async fn[Env] McpServer::handle_progressive_call(
  self : McpServer[Env],
  env : Env,
  principal : @core.Principal?,
  args : Map[String, Json],
  fallback_replay_key : String?,
  deps : @core.RuntimeDeps,
) -> Result[(Json, @core.McpOutputMode), @spec.Fault] {
  for k, _ in args {
    if k != "tool_name" && k != "arguments" && k != "idempotency_key" {
      return Err(
        @spec.Fault::validation([
          {
            pointer: @schema.join_pointer("", k),
            code: "object.unknown_key",
            message: "unknown property '\{k}'",
          },
        ]),
      )
    }
  }
  let target_tool = match args.get("tool_name") {
    Some(String(s)) if s.trim().to_owned() != "" => s.trim().to_owned()
    _ =>
      return Err(
        @spec.Fault::validation([
          {
            pointer: "/tool_name",
            code: "string.min_length",
            message: "tool_name must be a non-empty string",
          },
        ]),
      )
  }
  let inner_args : Json = match args.get("arguments") {
    None => Json::object(Map([]))
    Some(Object(_) as obj) => obj
    Some(_) =>
      return Err(
        @spec.Fault::validation([
          {
            pointer: "/arguments",
            code: "type.expected_object",
            message: "arguments must be a JSON object",
          },
        ]),
      )
  }
  let arg_replay_key : String? = match args.get("idempotency_key") {
    None => None
    Some(String(s)) => {
      let trimmed = s.trim().to_owned()
      if trimmed == "" {
        return Err(
          @spec.Fault::validation([
            {
              pointer: "/idempotency_key",
              code: "string.min_length",
              message: "idempotency_key must not be empty",
            },
          ]),
        )
      }
      Some(trimmed)
    }
    Some(_) =>
      return Err(
        @spec.Fault::validation([
          {
            pointer: "/idempotency_key",
            code: "type.expected_string",
            message: "idempotency_key must be a string",
          },
        ]),
      )
  }
  let replay_key = match (arg_replay_key, fallback_replay_key) {
    (Some(ak), Some(fk)) =>
      if ak == fk {
        Some(ak)
      } else {
        return Err(
          @spec.Fault::validation(
            [
              {
                pointer: "/idempotency_key",
                code: "input.duplicate_conflict",
                message: "conflicting idempotency_key and _meta.idempotencyKey/header",
              },
            ],
            code="input.duplicate_conflict",
            message="conflicting idempotency keys",
          ),
        )
      }
    (Some(ak), None) => Some(ak)
    (None, Some(fk)) => Some(fk)
    (None, None) => None
  }
  let req_meta = match replay_key {
    Some(k) => @core.RequestMeta::new(replay_key=k)
    None => @core.RequestMeta::default()
  }
  match
    self.app.invoke_mcp_tool_with_shape(
      target_tool,
      env,
      principal,
      inner_args,
      deps~,
      req=req_meta,
    ) {
    Some(res) => res
    None =>
      Err(
        @spec.Fault::not_found(
          code="mcp.tool_not_found",
          message="unknown MCP tool '\{target_tool}'",
          hint="Call webbit_list_toolsets and webbit_describe_op to inspect visible MCP tools.",
        ),
      )
  }
}

///|
fn emit_meta_trace(
  deps : @core.RuntimeDeps,
  tool_name : String,
  principal : @core.Principal?,
  succeeded : Bool,
  fault_code? : String,
) -> Unit {
  if deps.trace is Some(sink) {
    sink.emit(
      @core.TraceEvent::new(
        op_name="mcp.\{tool_name}",
        tenant?=principal.map(p => p.tenant),
        subject?=principal.map(p => p.subject),
        succeeded~,
        fault_code?,
      ),
    )
  }
}

///|
async fn[Env] McpServer::handle_tools_call(
  self : McpServer[Env],
  id : JsonRpcId,
  env : Env,
  principal : @core.Principal?,
  params : Json?,
  header_replay_key : String?,
  deps : @core.RuntimeDeps,
) -> McpDispatchOutcome {
  guard params is Some(Object(pm)) else {
    return Response(
      jsonrpc_err(
        Some(id),
        -32602,
        "tools/call requires an object params payload",
      ),
    )
  }
  let tool_name = match pm.get("name") {
    Some(String(raw_name)) => {
      let trimmed = raw_name.trim().to_owned()
      if trimmed == "" {
        return Response(
          jsonrpc_err(
            Some(id),
            -32602,
            "tools/call requires non-empty string params.name",
          ),
        )
      }
      trimmed
    }
    _ =>
      return Response(
        jsonrpc_err(
          Some(id),
          -32602,
          "tools/call requires non-empty string params.name",
        ),
      )
  }
  let args_map : Map[String, Json] = match pm.get("arguments") {
    None => Map([])
    Some(Object(m)) => m
    Some(_) =>
      return Response(
        jsonrpc_err(
          Some(id),
          -32602,
          "tools/call params.arguments must be a JSON object",
        ),
      )
  }
  let replay_key = match extract_meta_replay_key(pm, header_replay_key) {
    Ok(k) => k
    Err(msg) => return Response(jsonrpc_err(Some(id), -32602, msg))
  }

  let progressive_active = self.is_progressive_active(principal)
  if progressive_active {
    if tool_name == "webbit_list_toolsets" {
      if args_map.length() > 0 {
        let errs : Array[@schema.FieldError] = []
        for k, _ in args_map {
          errs.push({
            pointer: @schema.join_pointer("", k),
            code: "object.unknown_key",
            message: "unknown property '\{k}'",
          })
        }
        emit_meta_trace(
          deps,
          tool_name,
          principal,
          false,
          fault_code="input.invalid",
        )
        return Response(
          jsonrpc_ok(id, tool_fault_result(@spec.Fault::validation(errs))),
        )
      }
      let toolsets = self.app.list_toolsets(principal?, mcp_only=true)
      let payload = Json::object(
        Map([("toolsets", Json::array(toolsets.map(s => Json::string(s))))]),
      )
      emit_meta_trace(deps, tool_name, principal, true)
      return Response(jsonrpc_ok(id, tool_ok_result(payload, Object)))
    }
    if tool_name == "webbit_describe_op" {
      return match self.handle_progressive_describe(args_map, principal, deps) {
        Ok(payload) => {
          emit_meta_trace(deps, tool_name, principal, true)
          Response(jsonrpc_ok(id, tool_ok_result(payload, Object)))
        }
        Err(fault) => {
          emit_meta_trace(
            deps,
            tool_name,
            principal,
            false,
            fault_code=fault.code,
          )
          Response(jsonrpc_ok(id, tool_fault_result(fault)))
        }
      }
    }
    if tool_name == "webbit_call_op" {
      return match
        self.handle_progressive_call(env, principal, args_map, replay_key, deps) {
        Ok((payload, mode)) => {
          emit_meta_trace(deps, tool_name, principal, true)
          Response(jsonrpc_ok(id, tool_ok_result(payload, mode)))
        }
        Err(fault) => {
          emit_meta_trace(
            deps,
            tool_name,
            principal,
            false,
            fault_code=fault.code,
          )
          Response(jsonrpc_ok(id, tool_fault_result(fault)))
        }
      }
    }
    return Response(
      jsonrpc_err(
        Some(id),
        -32602,
        "progressive discovery is active; invoke '\{tool_name}' via webbit_call_op",
      ),
    )
  }

  let req_meta = match replay_key {
    Some(k) => @core.RequestMeta::new(replay_key=k)
    None => @core.RequestMeta::default()
  }
  match
    self.app.invoke_mcp_tool_with_shape(
      tool_name,
      env,
      principal,
      Json::object(args_map),
      deps~,
      req=req_meta,
    ) {
    None =>
      Response(jsonrpc_err(Some(id), -32602, "unknown MCP tool '\{tool_name}'"))
    Some(Ok((out_json, mode))) =>
      Response(jsonrpc_ok(id, tool_ok_result(out_json, mode)))
    Some(Err(fault)) => Response(jsonrpc_ok(id, tool_fault_result(fault)))
  }
}

///|
fn is_valid_error_object(raw : Json) -> Bool {
  guard raw is Object(em) else { return false }
  let has_int_code = match em.get("code") {
    Some(c) => parse_rpc_id(c) is Some(Int(_))
    None => false
  }
  let has_str_msg = em.get("message") is Some(String(_))
  has_int_code && has_str_msg
}

///|
fn validate_client_response_envelope(
  m : Map[String, Json],
  protocol_version : String,
) -> Bool {
  let has_result = m.contains("result")
  let has_error = m.contains("error")
  if has_result && has_error {
    return false
  }
  if has_result {
    guard m.get("result") is Some(Object(rm)) else { return false }
    if rm.get("_meta") is Some(meta) && !(meta is Object(_)) {
      return false
    }
    match m.get("id") {
      Some(raw_id) => parse_rpc_id(raw_id) is Some(_)
      None => false
    }
  } else if has_error {
    guard m.get("error") is Some(err_val) && is_valid_error_object(err_val) else {
      return false
    }
    match m.get("id") {
      None => protocol_version == "2025-11-25"
      Some(raw_id) => parse_rpc_id(raw_id) is Some(_)
    }
  } else {
    false
  }
}

///|
fn validate_common_params_envelope(params : Json?) -> String? {
  match params {
    None => None
    Some(Object(pm)) =>
      match pm.get("_meta") {
        None | Some(Object(_)) => None
        Some(_) => Some("params._meta must be a JSON object")
      }
    Some(_) => Some("params must be a JSON object when provided")
  }
}

///|
/// Shared cancellation classifier used by both STDIO fast-path `peek_stdio_line`
/// and full protocol dispatch so invalid envelopes (e.g. `_meta: false`) never
/// trigger cancellation on the fast path while being rejected by dispatch.
fn classify_cancel_notification(
  rpc_method : String,
  params : Json?,
) -> JsonRpcId? {
  if rpc_method != "notifications/cancelled" {
    return None
  }
  if validate_common_params_envelope(params) is Some(_) {
    return None
  }
  if params is Some(Object(pm)) && pm.get("requestId") is Some(rid) {
    parse_rpc_id(rid)
  } else {
    None
  }
}

///|
async fn[Env] McpServer::dispatch_single_object(
  self : McpServer[Env],
  env : Env,
  principal : @core.Principal?,
  m : Map[String, Json],
  header_replay_key : String?,
  deps : @core.RuntimeDeps,
  protocol_version : String,
) -> McpDispatchOutcome {
  if m.get("jsonrpc") != Some(Json::string("2.0")) {
    return HttpBadRequest(
      jsonrpc_err(
        None,
        -32600,
        "Invalid Request: missing or unsupported jsonrpc version (expected '2.0')",
      ),
    )
  }
  if m.get("method") is None {
    if m.contains("result") || m.contains("error") {
      if validate_client_response_envelope(m, protocol_version) {
        return Accepted
      }
      return HttpBadRequest(
        jsonrpc_err(
          None,
          -32600,
          "Invalid Request: malformed JSON-RPC response envelope",
        ),
      )
    }
    return HttpBadRequest(
      jsonrpc_err(None, -32600, "Invalid Request: missing method"),
    )
  }
  guard m.get("method") is Some(String(rpc_method)) else {
    return HttpBadRequest(
      jsonrpc_err(None, -32600, "Invalid Request: method must be a string"),
    )
  }
  let id_opt : JsonRpcId? = match m.get("id") {
    None => None
    Some(raw_id) =>
      match parse_rpc_id(raw_id) {
        Some(valid_id) => Some(valid_id)
        None =>
          return HttpBadRequest(
            jsonrpc_err(
              None,
              -32600,
              "Invalid Request: id must be a string or exact integer (never null)",
            ),
          )
      }
  }
  let params = m.get("params")

  match id_opt {
    None => {
      if validate_common_params_envelope(params) is Some(err_msg) {
        return HttpBadRequest(
          jsonrpc_err(None, -32600, "Invalid Request: \{err_msg}"),
        )
      }
      match classify_cancel_notification(rpc_method, params) {
        Some(target_id) => CancelRequested(target_id)
        None => Accepted
      }
    }
    Some(id) => {
      if validate_common_params_envelope(params) is Some(err_msg) {
        return Response(jsonrpc_err(Some(id), -32602, err_msg))
      }
      self.dispatch_request(
        id, rpc_method, params, env, principal, header_replay_key, deps,
      ) catch {
        _ => {
          if deps.trace is Some(sink) {
            sink.emit(
              @core.TraceEvent::new(
                op_name="mcp.\{rpc_method}",
                tenant?=principal.map(p => p.tenant),
                subject?=principal.map(p => p.subject),
                succeeded=false,
                fault_code="internal.error",
              ),
            )
          }
          Response(jsonrpc_err(Some(id), -32603, "Internal error"))
        }
      }
    }
  }
}

///|
/// Dispatch a single raw UTF-8 JSON-RPC 2.0 message string through the MCP
/// protocol engine (`2025-11-25` / `2025-06-18`; unconditionally rejects
/// JSON-RPC batch arrays with `-32600` and maps unexpected non-cancellation
/// errors to `-32603`).
pub async fn[Env] McpServer::dispatch_raw(
  self : McpServer[Env],
  env : Env,
  principal : @core.Principal?,
  raw_json : String,
  header_replay_key? : String,
  deps? : @core.RuntimeDeps,
  protocol_version~ : String = "2025-11-25",
) -> McpDispatchOutcome {
  let parsed = try @json.parse(raw_json, reject_duplicate_keys=true) catch {
    _ =>
      return HttpBadRequest(
        jsonrpc_err(None, -32700, "Parse error: invalid JSON payload"),
      )
  } noraise {
    v => v
  }
  self.dispatch_json(
    env,
    principal,
    parsed,
    header_replay_key?,
    deps?,
    protocol_version~,
  )
}

///|
/// Dispatch an already-parsed JSON value through the MCP JSON-RPC 2.0 protocol engine.
pub async fn[Env] McpServer::dispatch_json(
  self : McpServer[Env],
  env : Env,
  principal : @core.Principal?,
  msg : Json,
  header_replay_key? : String,
  deps? : @core.RuntimeDeps,
  protocol_version~ : String = "2025-11-25",
) -> McpDispatchOutcome {
  let effective_deps = deps.unwrap_or(self.config.deps)
  match msg {
    Array(_) =>
      HttpBadRequest(
        jsonrpc_err(
          None,
          -32600,
          "Invalid Request: JSON-RPC batch arrays are not supported",
        ),
      )
    Object(m) =>
      self.dispatch_single_object(
        env, principal, m, header_replay_key, effective_deps, protocol_version,
      )
    _ =>
      HttpBadRequest(
        jsonrpc_err(
          None,
          -32600,
          "Invalid Request: message must be a JSON object",
        ),
      )
  }
}

///|
async fn[Env] McpServer::dispatch_request(
  self : McpServer[Env],
  id : JsonRpcId,
  rpc_method : String,
  params : Json?,
  env : Env,
  principal : @core.Principal?,
  header_replay_key : String?,
  deps : @core.RuntimeDeps,
) -> McpDispatchOutcome {
  match rpc_method {
    "initialize" => self.handle_initialize(id, params)
    "ping" => Response(jsonrpc_ok(id, Json::object(Map([]))))
    "tools/list" => self.handle_tools_list(id, params, principal, deps)
    "tools/call" =>
      self.handle_tools_call(
        id, env, principal, params, header_replay_key, deps,
      )
    _ =>
      Response(
        jsonrpc_err(Some(id), -32601, "Method not found: '\{rpc_method}'"),
      )
  }
}
