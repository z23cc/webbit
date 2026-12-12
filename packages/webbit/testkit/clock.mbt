///|
/// Deterministic monotonic clock for zero-sleep TTL and replay tests.
pub struct VirtualClock {
  priv mut current_ms : Int64
}

///|
/// Create a `VirtualClock` initialized at `start_ms` (default `1_000L`).
pub fn VirtualClock::new(start_ms~ : Int64 = 1_000L) -> VirtualClock {
  { current_ms: start_ms, }
}

///|
/// Return the current virtual timestamp in milliseconds.
pub fn VirtualClock::now(self : VirtualClock) -> Int64 {
  self.current_ms
}

///|
/// Advance the monotonic clock by a non-negative `delta_ms`.
/// Aborts on negative deltas to surface sign mistakes immediately in tests.
pub fn VirtualClock::advance(self : VirtualClock, delta_ms : Int64) -> Unit {
  if delta_ms < 0L {
    abort(
      "VirtualClock::advance requires non-negative delta_ms, got \{delta_ms}",
    )
  }
  self.current_ms += delta_ms
}

///|
/// Return a `() -> Int64` closure suitable for `MemoryIdempotencyStore::new(now_ms~)`.
pub fn VirtualClock::as_fn(self : VirtualClock) -> () -> Int64 {
  () => self.current_ms
}

///|
/// Construct a standalone `MemoryIdempotencyStore` driven by this deterministic clock.
pub fn VirtualClock::idempotency_store(
  self : VirtualClock,
) -> @core.MemoryIdempotencyStore {
  @core.MemoryIdempotencyStore::new(now_ms=self.as_fn())
}
