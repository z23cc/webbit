///|
priv struct CheckedRoute {
  verb : @spec.HttpMethod
  path : String
  segments : Array[@spec.RouteSegment]
  auto_head : Bool
}

///|
priv struct RouteChecks {
  routes : Array[CheckedRoute]
  mount_discovery : Bool
}

///|
/// An explicit binding wins ties with automatic HEAD. Equal scores for
/// the same verb are already reported by the declaration checks.
fn RouteChecks::shadowed(
  self : RouteChecks,
  verb : @spec.HttpMethod,
  actual : Array[String],
  score : Int32,
) -> Bool {
  if actual == ["mcp"] ||
    (
      self.mount_discovery &&
      (actual == ["llms.txt"] || actual == ["openapi.json"])
    ) {
    return true
  }
  for route in self.routes {
    if (route.verb == verb || (verb == Head && route.auto_head)) &&
      @spec.match_segments(route.segments, actual) is Some((_, other_score)) &&
      other_score > score {
      return true
    }
  }
  false
}

///|
fn[I : Eq] roundtrip_body(
  schema : @schema.Schema[I],
  sample : I,
  rest : Map[String, Json],
  params : Map[String, String],
) -> Result[Unit, String] {
  let body = @json.parse(
    Json::object(rest).stringify(),
    reject_duplicate_keys=true,
  ) catch {
    _ => return Err("invalid JSON body")
  }
  guard body is Object(fields) else { return Err("expected a JSON object") }
  if !params.is_empty() {
    guard schema.json_schema() is { "properties": Object(props), .. } else {
      return Err("missing path properties")
    }
    for name, raw in params {
      let ptr = @schema.join_pointer("", name)
      match @schema.coerce_url_scalar(raw, props.get(name), ptr) {
        Ok(v) => fields[name] = v
        Err(e) => return Err(ptr + " " + e.code)
      }
    }
  }
  match schema.decode(body) {
    Ok(decoded) if decoded == sample => Ok(())
    _ => Err("HTTP input changed on round-trip")
  }
}

///|
fn[I : Eq] RouteChecks::check_samples(
  self : RouteChecks,
  http : @spec.HttpBind,
  segments : Array[@spec.RouteSegment],
  schema : @schema.Schema[I],
  samples : Array[I],
  push_issue : (String, String) -> Unit,
) -> Unit {
  let body = http.verb is (Post | Put | Patch)
  for index, sample in samples {
    let label = "\{http.verb.as_str()} sample \{index}"
    let (actual, rest) = match
      @spec.split_http_input(segments, schema.encode(sample)) {
      Ok(pair) => pair
      Err(msg) => {
        // Non-body verbs already report the field through the query check.
        if body {
          push_issue("verify.http_roundtrip_mismatch", "\{label}: \{msg}")
        }
        continue
      }
    }
    guard @spec.match_segments(segments, actual) is Some((params, score)) else {
      push_issue(
        "verify.http_roundtrip_mismatch",
        "\{label} did not match its own route",
      )
      continue
    }
    if !params.is_empty() && self.shadowed(http.verb, actual, score) {
      push_issue(
        "verify.http_sample_shadowed",
        "\{label} resolves to a different route or framework mount",
      )
    }
    if body && roundtrip_body(schema, sample, rest, params) is Err(msg) {
      push_issue("verify.http_roundtrip_mismatch", "\{label}: \{msg}")
    }
  }
}
