///|
/// Transport-level observability event emitted by `z23cc/webbit_native/runtime`.
/// Complements `@wb.TraceSink` with connection, HTTP status/timeout, graceful
/// shutdown, and STDIO admission/backpressure signals that `App` cannot observe.
#derive(Debug, Eq)
pub(all) enum RuntimeEvent {
  HttpConnectionOpened(active_connections~ : Int32)
  HttpConnectionClosed(active_connections~ : Int32)
  HttpRequestCompleted(
    verb~ : String,
    path~ : String,
    status~ : Int32,
    duration_ms~ : Int64,
  )
  HttpRequestTimedOut(stage~ : String)
  HttpShutdownStarted(grace_ms~ : Int32)
  HttpShutdownCompleted(forced~ : Bool)
  StdioFrameRejected(reason~ : String)
  StdioRequestBusy(limit~ : Int32)
  StdioRequestCancelled
  StdioBackpressure(queue_cap~ : Int32)
}

///|
/// Synchronous, non-blocking observer receiving native runtime transport events.
/// Implementations must not block the event loop or panic.
pub(open) trait RuntimeObserver {
  fn on_event(Self, RuntimeEvent) -> Unit
}

///|
/// In-memory `RuntimeObserver` capturing `RuntimeEvent` records for tests and diagnostics.
pub struct MemoryRuntimeObserver {
  events : Array[RuntimeEvent]
}

///|
/// Create an empty `MemoryRuntimeObserver`.
pub fn MemoryRuntimeObserver::new() -> MemoryRuntimeObserver {
  { events: [], }
}

///|
pub impl RuntimeObserver for MemoryRuntimeObserver with fn on_event(self, event) {
  self.events.push(event)
}

///|
fn emit_runtime_event(
  observer : &RuntimeObserver?,
  event : RuntimeEvent,
) -> Unit {
  if observer is Some(obs) {
    obs.on_event(event)
  }
}
