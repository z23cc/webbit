///|
/// Explicit authorization boundary: `access` drives both runtime gating and
/// discovery filtering; `grant_fn` builds the handler's typed capability `C`.
pub struct Policy[Env, C] {
  access : @spec.Access
  priv grant_fn : async (Env, Principal?) -> C raise PolicyError
  /// Whether `grant_fn` can raise `PolicyError` at all. `access` alone does not
  /// answer this: a `Public` operation whose grant rejects a caller still
  /// returns `auth.unauthorized` / `auth.forbidden`, and its published fault
  /// catalog has to say so.
  priv can_reject : Bool
}

///|
/// Public policy allowing anonymous and authenticated callers with `Unit` capability.
pub fn[Env] Policy::public_unit() -> Policy[Env, Unit] {
  { access: Public, grant_fn: (_, _) => (), can_reject: false, }
}

///|
/// Public policy allowing anonymous callers while constructing a typed capability `C`.
pub fn[Env, C] Policy::public_with(
  grant : async (Env, Principal?) -> C raise PolicyError,
) -> Policy[Env, C] {
  { access: Public, grant_fn: grant, can_reject: true, }
}

///|
/// Authenticated policy checking required `scopes` pre-decode and constructing `C`.
pub fn[Env, C] Policy::authenticated(
  scopes~ : Array[String] = [],
  grant~ : async (Env, Principal) -> C raise PolicyError,
) -> Policy[Env, C] {
  {
    access: Authenticated(scopes),
    grant_fn: (env, principal_opt) => {
      match principal_opt {
        None => raise Unauthenticated("authentication required")
        Some(p) => grant(env, p)
      }
    },
    can_reject: true,
  }
}

///|
/// Stock scope-only policy that yields the verified `Principal` directly.
pub fn[Env] Policy::require_scopes(
  scopes : Array[String],
) -> Policy[Env, Principal] {
  Policy::authenticated(scopes~, grant=(_, p) => p)
}
