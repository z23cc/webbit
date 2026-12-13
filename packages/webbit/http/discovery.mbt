///|
/// Configuration for built-in `/llms.txt` and `/openapi.json` discovery mounts.
#derive(Debug, Eq)
pub struct DiscoveryConfig {
  title : String
  version : String
  description : String
  llms_max_chars : Int32
  server_url : String?
}

///|
/// Construct a `DiscoveryConfig` controlling `/llms.txt` budget (`llms_max_chars`)
/// and OpenAPI 3.1 service metadata.
pub fn DiscoveryConfig::new(
  title~ : String = "Webbit Service",
  version~ : String = "0.1.0",
  description~ : String = "Agent-first HTTP and MCP API",
  llms_max_chars~ : Int32 = 16_000,
  server_url? : String,
) -> DiscoveryConfig {
  { title, version, description, llms_max_chars, server_url, }
}

///|
fn effect_label(effect : @spec.Effect) -> String {
  match effect {
    ReadOnly => "read-only"
    Mutating => "mutating"
    Destructive => "destructive"
  }
}

///|
/// Render a compact `/llms.txt` strictly filtered by caller visibility.
pub fn[Env] render_llms_txt(
  app : @core.App[Env],
  config : DiscoveryConfig,
  principal? : @core.Principal,
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  mcp_mounted~ : Bool = false,
  include_mcp_names~ : Bool = true,
) -> String {
  let buf = StringBuilder()
  buf.write_string("# \{config.title} (v\{config.version})\n\n")
  buf.write_string("> \{config.description}\n\n")
  buf.write_string("## Discovery Endpoints\n")
  buf.write_string("- OpenAPI 3.1: `GET /openapi.json`\n")
  if mcp_mounted {
    buf.write_string("- MCP Streamable HTTP: `POST /mcp`\n")
  }
  buf.write_char('\n')

  let local_mcp = mcp_mounted && include_mcp_names
  let toolsets : Map[String, Array[@core.OpMeta]] = Map([])
  for op in app.discover_http(principal?, local_mcp~) {
    match toolsets.get(op.toolset) {
      Some(ops) => ops.push(op)
      None => toolsets[op.toolset] = [op]
    }
  }
  if toolsets.is_empty() {
    buf.write_string(
      "## Operations\n\nNo public operations available. Authenticate to discover scoped capabilities.\n",
    )
    return buf.to_string()
  }

  buf.write_string("## Operations\n")
  for ts, ops in toolsets {
    buf.write_string("\n### \{ts}\n")
    for op in ops {
      let mut line = "- `\{op.name}`"
      if op.http is Some(h) {
        line = "\{line} [\{verb_to_string(h.verb)} \{h.path}]"
      }
      if local_mcp && op.mcp is Some(m) {
        line = "\{line} [mcp:\{m.resolved_name(op.name)}]"
      }
      let idem = if op.idempotent { ", idempotent" } else { "" }
      line = "\{line} (\{effect_label(op.effect)}\{idem}): \{op.summary}"
      // The header works on both HTTP operations and mounted MCP requests.
      if op.replay_info(deps, principal, "Idempotency-Key") is Some(info) {
        let mode = if info.required { "required" } else { "optional" }
        let how = if info.available {
          "Idempotency-Key \{mode}, reuse with unchanged arguments"
        } else {
          info.guidance
        }
        line = "\{line} | \{how}"
      }
      if op.fault_catalog.length() > 0 {
        let codes = op.fault_catalog.map(f => f.code).join(", ")
        line = "\{line} | faults: \{codes}"
      }
      buf.write_string("\{line}\n")
    }
  }
  buf.to_string()
}

///|
fn extract_template_params(path : String) -> Array[String] {
  let out : Array[String] = []
  if @spec.parse_route_path(path) is Ok(segments) {
    for seg in segments {
      if seg is Param(name) {
        out.push(name)
      }
    }
  }
  out
}

///|
fn clone_json(value : Json) -> Json {
  value.transform(Replacer((_, v) => Some(v)))
}

///|
fn strip_path_params_from_body_schema(
  input_schema : Json,
  path_params : Set[String],
) -> (Json, Bool)? {
  // The same operation metadata also supplies MCP inputSchema.
  let body = clone_json(input_schema)
  guard body is Object(fields) else { return Some((body, true)) }
  if @schema.is_dynamic_map_schema(body) {
    let required = fields.get("minProperties") is Some(Number(n, ..)) && n > 0.0
    return Some((body, required))
  }
  guard fields.get("properties") is Some(Object(props)) else { return None }
  for name in path_params {
    props.remove(name)
  }
  guard !props.is_empty() else { return None }
  guard fields.get("required") is Some(Array(required)) else {
    return Some((body, false))
  }
  let remaining = required.filter(key => {
    key is String(name) && !path_params.contains(name)
  })
  if remaining.is_empty() {
    fields.remove("required")
  } else {
    fields["required"] = Json::array(remaining)
  }
  Some((body, !remaining.is_empty()))
}

///|
fn extract_query_parameters(
  input_schema : Json,
  path_params : Set[String],
) -> Array[Json] {
  let params : Array[Json] = []
  guard input_schema is Object(m) else { return params }
  let required_set : Set[String] = Set([])
  if m.get("required") is Some(Array(reqs)) {
    for r in reqs {
      if r is String(name) {
        required_set.insert(name)
      }
    }
  }
  guard m.get("properties") is Some(Object(props)) else { return params }
  for pk, pv in props {
    if path_params.contains(pk) || !@schema.is_query_bindable_schema(pv) {
      continue
    }
    let p : Map[String, Json] = Map([])
    p["name"] = Json::string(pk)
    p["in"] = Json::string("query")
    p["required"] = Json::boolean(required_set.contains(pk))
    p["schema"] = clone_json(pv)
    params.push(Json::object(p))
  }
  params
}

///|
/// Render an OpenAPI 3.1.0 document strictly filtered by caller visibility.
/// Uses empty scope arrays for `http/bearer` per OpenAPI 3.1 (advertising required
/// scopes in `x-webbit-scopes`) and sets `requestBody.required` accurately.
pub fn[Env] render_openapi_json(
  app : @core.App[Env],
  config : DiscoveryConfig,
  principal? : @core.Principal,
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
) -> Json {
  let doc : Map[String, Json] = Map([])
  doc["openapi"] = Json::string("3.1.0")

  let info : Map[String, Json] = Map([])
  info["title"] = Json::string(config.title)
  info["version"] = Json::string(config.version)
  info["description"] = Json::string(config.description)
  doc["info"] = Json::object(info)

  if config.server_url is Some(url) {
    let srv : Map[String, Json] = Map([])
    srv["url"] = Json::string(url)
    doc["servers"] = Json::array([Json::object(srv)])
  }

  let paths : Map[String, Map[String, Json]] = Map([])
  let mut uses_bearer = false

  for op in app.discover_http(principal?) {
    guard op.http is Some(http) else { continue }
    let path_param_names = extract_template_params(http.path)
    let path_param_set : Set[String] = Set([])
    let parameters : Array[Json] = []
    for pname in path_param_names {
      path_param_set.insert(pname)
      let p : Map[String, Json] = Map([])
      p["name"] = Json::string(pname)
      p["in"] = Json::string("path")
      p["required"] = Json::boolean(true)
      let pschema = prop_schema(op.input_schema, pname).unwrap_or(
        Json::object(Map([("type", Json::string("string"))])),
      )
      p["schema"] = clone_json(pschema)
      parameters.push(Json::object(p))
    }

    let op_obj : Map[String, Json] = Map([])
    op_obj["operationId"] = Json::string(op.name)
    op_obj["summary"] = Json::string(op.summary)
    op_obj["tags"] = Json::array([Json::string(op.toolset)])
    op_obj["x-webbit-idempotent"] = Json::boolean(op.idempotent)
    if op.replay_info(deps, principal, "Idempotency-Key") is Some(info) {
      op_obj["x-webbit-replay"] = info.to_json(include_guidance=!info.available)
      if info.available {
        parameters.push(
          Json::object(
            Map([
              ("name", Json::string("Idempotency-Key")),
              ("in", Json::string("header")),
              ("required", Json::boolean(info.required)),
              ("description", Json::string(info.guidance)),
              (
                "schema",
                Json::object(
                  Map([
                    ("type", Json::string("string")),
                    ("minLength", Json::number(1.0)),
                  ]),
                ),
              ),
            ]),
          ),
        )
      }
    }

    match op.access {
      Public => op_obj["security"] = Json::array([])
      Authenticated(scopes) => {
        uses_bearer = true
        let sec : Map[String, Json] = Map([])
        sec["bearerAuth"] = Json::array([])
        op_obj["security"] = Json::array([Json::object(sec)])
        if scopes.length() > 0 {
          op_obj["x-webbit-scopes"] = Json::array(
            scopes.map(s => Json::string(s)),
          )
        }
      }
    }

    let verb_key = verb_to_string(http.verb).to_lower()
    if http.verb == Post || http.verb == Put || http.verb == Patch {
      if strip_path_params_from_body_schema(op.input_schema, path_param_set)
        is Some((body_schema, is_required)) {
        let app_json : Map[String, Json] = Map([])
        app_json["schema"] = body_schema
        let content : Map[String, Json] = Map([])
        content["application/json"] = Json::object(app_json)
        let rb : Map[String, Json] = Map([])
        rb["required"] = Json::boolean(is_required)
        rb["content"] = Json::object(content)
        op_obj["requestBody"] = Json::object(rb)
      }
    } else {
      for qp in extract_query_parameters(op.input_schema, path_param_set) {
        parameters.push(qp)
      }
    }

    if parameters.length() > 0 {
      op_obj["parameters"] = Json::array(parameters)
    }

    let ok_resp : Map[String, Json] = Map([])
    if http.success_status == 204 {
      ok_resp["description"] = Json::string("No Content")
    } else if http.verb == Head {
      ok_resp["description"] = Json::string("Success")
    } else {
      let ok_media : Map[String, Json] = Map([])
      ok_media["schema"] = clone_json(op.output_schema)
      let ok_content : Map[String, Json] = Map([])
      ok_content["application/json"] = Json::object(ok_media)
      ok_resp["description"] = Json::string("Success")
      ok_resp["content"] = Json::object(ok_content)
    }
    let responses : Map[String, Json] = Map([])
    responses[http.success_status.to_string()] = Json::object(ok_resp)
    op_obj["responses"] = Json::object(responses)

    match paths.get(http.path) {
      Some(item) => item[verb_key] = Json::object(op_obj)
      None => {
        let item : Map[String, Json] = Map([])
        item[verb_key] = Json::object(op_obj)
        paths[http.path] = item
      }
    }
  }

  let paths_json : Map[String, Json] = Map([])
  for p, item in paths {
    paths_json[p] = Json::object(item)
  }
  doc["paths"] = Json::object(paths_json)

  if uses_bearer {
    let bearer : Map[String, Json] = Map([])
    bearer["type"] = Json::string("http")
    bearer["scheme"] = Json::string("bearer")
    let schemes : Map[String, Json] = Map([])
    schemes["bearerAuth"] = Json::object(bearer)
    let components : Map[String, Json] = Map([])
    components["securitySchemes"] = Json::object(schemes)
    doc["components"] = Json::object(components)
  }

  Json::object(doc)
}

///|
/// Verify public `/llms.txt` fits within the configured token/character budget.
pub fn[Env] verify_discovery_budget(
  app : @core.App[Env],
  config : DiscoveryConfig,
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  mcp_mounted~ : Bool = false,
  include_mcp_names~ : Bool = true,
) -> Array[@core.VerifyIssue] {
  let txt = render_llms_txt(
    app,
    config,
    deps~,
    mcp_mounted~,
    include_mcp_names~,
  )
  if txt.length() > config.llms_max_chars {
    [
      @core.VerifyIssue::new(
        op_name="/llms.txt",
        code="verify.llms_budget_exceeded",
        message="public /llms.txt length (\{txt.length()} chars) exceeds budget (\{config.llms_max_chars})",
      ),
    ]
  } else {
    []
  }
}
