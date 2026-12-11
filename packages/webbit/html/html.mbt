///|
/// Opaque XSS-safe HTML fragment. Text nodes and attribute values are always
/// escaped; `el(...)` blocks raw-text & active/dangerous elements (`script`,
/// `style`, `iframe`, `object`, `embed`, `base`, `template`, `svg`, `math`,
/// `noscript`), strips `on*`, `srcdoc`, `style`, `http-equiv`, and `xmlns`
/// attributes, and enforces URL allowlists on `href`/`action`/`src`/`xlink:href`/
/// `srcset`/etc. Use `raw_trusted` exclusively for static trusted markup.
pub struct Html {
  priv chunks : Array[String]
}

///|
/// Render an `Html` value into a UTF-8 HTML string.
pub fn Html::render(self : Html) -> String {
  let sb = StringBuilder()
  for chunk in self.chunks {
    sb.write_string(chunk)
  }
  sb.to_string()
}

///|
/// Escape HTML special characters (`&`, `<`, `>`, `"`, `'`).
pub fn escape_html(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    match ch {
      '&' => sb.write_string("&amp;")
      '<' => sb.write_string("&lt;")
      '>' => sb.write_string("&gt;")
      '"' => sb.write_string("&quot;")
      '\'' => sb.write_string("&#39;")
      _ => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Verify a URL is safe for `href`, `action`, `src`, `formaction`, `xlink:href`,
/// or `srcset` candidates: allows relative paths starting with `/` (rejecting
/// protocol-relative `//` and `/\`), same-page `#...` anchors, or explicit
/// `http://` / `https://` URLs. Rejects `javascript:`, `data:`, `vbscript:`,
/// control characters, and leading/trailing whitespace.
pub fn is_safe_url(url : String) -> Bool {
  if url.length() == 0 {
    return false
  }
  if url.trim().to_owned() != url {
    return false
  }
  for ch in url {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7f {
      return false
    }
  }
  if url.has_prefix("#") {
    return true
  }
  if url.has_prefix("/") {
    return !url.has_prefix("//") && !url.has_prefix("/\\")
  }
  let lower = url.to_lower()
  if lower.has_prefix("http://") {
    return url.length() > 7
  }
  if lower.has_prefix("https://") {
    return url.length() > 8
  }
  false
}

///|
fn is_safe_srcset(raw : String) -> Bool {
  let trimmed = raw.trim().to_owned()
  if trimmed == "" {
    return false
  }
  let mut count = 0
  for part in trimmed.split(",") {
    let cand = part.trim().to_owned()
    if cand == "" {
      return false
    }
    let mut url_token = ""
    for ch in cand {
      if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
        break
      }
      url_token = url_token + ch.to_string()
    }
    if !is_safe_url(url_token) {
      return false
    }
    count += 1
  }
  count > 0
}

///|
fn is_ascii_alpha(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

///|
fn is_ascii_alnum(ch : Char) -> Bool {
  is_ascii_alpha(ch) || (ch >= '0' && ch <= '9')
}

///|
fn is_valid_tag_name(tag : String) -> Bool {
  let chars = tag.to_array()
  if chars.length() == 0 || !is_ascii_alpha(chars[0]) {
    return false
  }
  for i = 1; i < chars.length(); i = i + 1 {
    let ch = chars[i]
    if !is_ascii_alnum(ch) && ch != '-' {
      return false
    }
  }
  true
}

///|
fn is_forbidden_tag(tag_lower : String) -> Bool {
  match tag_lower {
    "script"
    | "style"
    | "iframe"
    | "object"
    | "embed"
    | "base"
    | "template"
    | "svg"
    | "math"
    | "noscript" => true
    _ => false
  }
}

///|
fn is_valid_attr_name(name : String) -> Bool {
  let chars = name.to_array()
  if chars.length() == 0 || !is_ascii_alpha(chars[0]) {
    return false
  }
  for i = 1; i < chars.length(); i = i + 1 {
    let ch = chars[i]
    if !is_ascii_alnum(ch) && ch != '-' && ch != '_' && ch != ':' {
      return false
    }
  }
  true
}

///|
fn is_forbidden_attr(attr_lower : String) -> Bool {
  if attr_lower.has_prefix("on") {
    return true
  }
  match attr_lower {
    "srcdoc" | "style" | "http-equiv" | "xmlns" => true
    _ => false
  }
}

///|
fn is_void_element(tag_lower : String) -> Bool {
  match tag_lower {
    "area"
    | "base"
    | "br"
    | "col"
    | "embed"
    | "hr"
    | "img"
    | "input"
    | "link"
    | "meta"
    | "param"
    | "source"
    | "track"
    | "wbr" => true
    _ => false
  }
}

///|
fn is_url_attr(attr_lower : String) -> Bool {
  match attr_lower {
    "href"
    | "action"
    | "src"
    | "formaction"
    | "poster"
    | "cite"
    | "data"
    | "xlink:href"
    | "background"
    | "ping" => true
    _ => false
  }
}

///|
fn is_srcset_attr(attr_lower : String) -> Bool {
  attr_lower == "srcset" || attr_lower == "imagesrcset"
}

///|
fn is_boolean_attr(attr_lower : String) -> Bool {
  match attr_lower {
    "required"
    | "selected"
    | "checked"
    | "disabled"
    | "readonly"
    | "multiple"
    | "hidden"
    | "novalidate"
    | "toolautosubmit" => true
    _ => false
  }
}

///|
/// Create an escaped text node.
pub fn text(s : String) -> Html {
  { chunks: [escape_html(s)], }
}

///|
/// Concatenate multiple `Html` nodes without adding a wrapper element.
pub fn fragment(children : Array[Html]) -> Html {
  let chunks : Array[String] = []
  for child in children {
    for c in child.chunks {
      chunks.push(c)
    }
  }
  { chunks, }
}

///|
/// Explicit escape hatch for pre-sanitized / static trusted HTML (such as
/// `<!DOCTYPE html>` or static `<script type="module" src="/app.js">`).
/// Never pass untrusted user input here.
pub fn raw_trusted(html : String) -> Html {
  { chunks: [html], }
}

///|
/// Create an XSS-safe HTML element:
/// - Rejects invalid tag names and active/raw-text elements (`script`, `style`,
///   `iframe`, `object`, `embed`, `base`, `template`, `svg`, `math`, `noscript`).
/// - Drops `on*` event handlers, `srcdoc`, `style`, `http-equiv`, `xmlns`, and
///   duplicate attributes (preserving first occurrence).
/// - Validates URL attributes (`href`/`action`/`src`/`xlink:href`/etc.) and
///   `srcset`/`imagesrcset` candidates against `is_safe_url`.
/// - Emits boolean attributes cleanly (omitting explicit `"false"`).
pub fn el(
  tag : String,
  attrs~ : Array[(String, String)] = [],
  children~ : Array[Html] = [],
) -> Html {
  if !is_valid_tag_name(tag) {
    return { chunks: [], }
  }
  let tag_lower = tag.to_lower()
  if is_forbidden_tag(tag_lower) {
    return { chunks: [], }
  }
  let sb = StringBuilder()
  sb.write_char('<')
  sb.write_string(tag_lower)
  let seen_attrs : Set[String] = Set([])
  for pair in attrs {
    if !is_valid_attr_name(pair.0) {
      continue
    }
    let attr_lower = pair.0.to_lower()
    if is_forbidden_attr(attr_lower) || seen_attrs.contains(attr_lower) {
      continue
    }
    if is_boolean_attr(attr_lower) {
      if pair.1.trim().to_owned().to_lower() == "false" {
        seen_attrs.insert(attr_lower)
        continue
      }
      seen_attrs.insert(attr_lower)
      sb.write_char(' ')
      sb.write_string(attr_lower)
      continue
    }
    if is_srcset_attr(attr_lower) {
      if !is_safe_srcset(pair.1) {
        continue
      }
      seen_attrs.insert(attr_lower)
      sb.write_char(' ')
      sb.write_string(attr_lower)
      sb.write_string("=\"")
      sb.write_string(escape_html(pair.1))
      sb.write_char('"')
      continue
    }
    seen_attrs.insert(attr_lower)
    let val = if is_url_attr(attr_lower) && !is_safe_url(pair.1) {
      "#"
    } else {
      pair.1
    }
    sb.write_char(' ')
    sb.write_string(attr_lower)
    sb.write_string("=\"")
    sb.write_string(escape_html(val))
    sb.write_char('"')
  }
  sb.write_char('>')
  if is_void_element(tag_lower) {
    return { chunks: [sb.to_string()], }
  }
  let chunks : Array[String] = [sb.to_string()]
  for child in children {
    for c in child.chunks {
      chunks.push(c)
    }
  }
  chunks.push("</\{tag_lower}>")
  { chunks, }
}
