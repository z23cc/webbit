///|
/// Trusted transport credential mode stamped exclusively by framework ingress.
#derive(Debug, Eq)
pub(all) enum CredentialMode {
  BearerToken
  SessionCookieCsrfVerified
  StdioLauncher
}

///|
/// Identity returned by a user-implemented `Authenticator` before the framework
/// stamps `CredentialMode` and enforces transport security gates.
#derive(Debug, Eq)
pub struct Identity {
  subject : String
  tenant : String
  scopes : Array[String]
}

///|
pub fn Identity::new(
  subject~ : String,
  tenant~ : String = "default",
  scopes~ : Array[String] = [],
) -> Identity {
  { subject, tenant, scopes, }
}

///|
/// Credential source reported by an `Authenticator`.
#derive(Debug, Eq)
pub(all) enum AuthVia {
  Bearer
  Cookie
}

///|
/// Checked authorization failure raised by `Policy::grant` or returned by `Authenticator`.
#derive(Debug, Eq)
pub(all) suberror PolicyError {
  Unauthenticated(String)
  Forbidden(String)
}

///|
pub impl @spec.IntoFault for PolicyError with fn fault(self) {
  match self {
    Unauthenticated(msg) => @spec.Fault::unauthorized(msg)
    Forbidden(msg) => @spec.Fault::forbidden(msg)
  }
}

///|
/// Single unambiguous result from `Authenticator::authenticate`.
#derive(Debug, Eq)
pub(all) enum AuthResult {
  Anonymous
  Authenticated(Identity, via~ : AuthVia)
  Invalid(PolicyError)
}

///|
/// Read-only request view passed to `Authenticator::authenticate`.
pub struct AuthInput {
  verb : @spec.HttpMethod
  path : String
  priv headers : Array[(String, String)]
}

///|
pub fn AuthInput::new(
  verb : @spec.HttpMethod,
  path : String,
  headers : Array[(String, String)],
) -> AuthInput {
  let normalized = headers.map(pair => (pair.0.to_lower(), pair.1))
  { verb, path, headers: normalized, }
}

///|
pub fn AuthInput::header(self : AuthInput, name : String) -> String? {
  let key = name.to_lower()
  for pair in self.headers {
    if pair.0 == key {
      return Some(pair.1)
    }
  }
  None
}

///|
pub fn AuthInput::headers_all(self : AuthInput, name : String) -> Array[String] {
  let key = name.to_lower()
  let out : Array[String] = []
  for pair in self.headers {
    if pair.0 == key {
      out.push(pair.1)
    }
  }
  out
}

///|
/// Core ingress authentication trait shared by HTTP and MCP Streamable HTTP.
pub(open) trait Authenticator {
  async fn authenticate(Self, AuthInput) -> AuthResult
}

///|
/// Verified caller identity constructed by ingress adapters (HTTP/MCP/STDIO)
/// and test fixtures; business handlers receive `Principal` via `Policy`.
#derive(Debug, Eq)
pub struct Principal {
  subject : String
  tenant : String
  scopes : Array[String]
  credential_mode : CredentialMode
}

///|
pub fn Principal::from_bearer(identity : Identity) -> Principal {
  {
    subject: identity.subject,
    tenant: identity.tenant,
    scopes: identity.scopes,
    credential_mode: BearerToken,
  }
}

///|
pub fn Principal::from_cookie_csrf_verified(identity : Identity) -> Principal {
  {
    subject: identity.subject,
    tenant: identity.tenant,
    scopes: identity.scopes,
    credential_mode: SessionCookieCsrfVerified,
  }
}

///|
pub fn Principal::from_stdio_launcher(
  subject~ : String,
  tenant~ : String = "default",
  scopes~ : Array[String] = [],
) -> Principal {
  { subject, tenant, scopes, credential_mode: StdioLauncher, }
}
