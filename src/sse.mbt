// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Incremental Server-Sent Events reader layered over a [`Stream`].
struct SseStream {
  stream : Stream
  parser : @sse.Parser
  buf : Array[@sse.Event]
  mut pos : Int32
  mut done : Bool
}

///|
/// Wrap a [`Stream`] as an incremental [`SseStream`].
pub fn Stream::sse(self : Stream, raw~ : Bool = false) -> SseStream {
  {
    stream: self,
    parser: @sse.Parser::new(raw~),
    buf: [],
    pos: 0,
    done: false,
  }
}

///|
/// Return the most recent `Last-Event-ID` seen on the stream.
pub fn SseStream::last_id(self : SseStream) -> String? {
  self.parser.last_id()
}

///|
/// Close the underlying HTTP [`Stream`].
pub fn SseStream::close(self : SseStream) -> Unit {
  self.done = true
  self.stream.close()
}

///|
/// Read the next SSE event from the stream, or `None` at EOF.
pub async fn SseStream::next(self : SseStream) -> @sse.Event? {
  while true {
    if self.pos < self.buf.length() {
      let ev = self.buf[self.pos]
      self.pos += 1
      if self.pos >= self.buf.length() {
        self.buf.clear()
        self.pos = 0
      }
      return Some(ev)
    }
    if self.done {
      return None
    }
    match self.stream.next() {
      Some(Data(bytes)) =>
        for ev in self.parser.push_bytes(bytes[:]) {
          self.buf.push(ev)
        }
      Some(End(_)) | None => {
        for ev in self.parser.finish() {
          self.buf.push(ev)
        }
        self.done = true
      }
    }
  } nobreak {
    None
  }
}

///|
/// Auto-reconnecting EventSource client tracking `Last-Event-ID` and server `retry:` hints.
struct SseClient {
  transport : &StreamTransport
  url : String
  headers : Array[(String, String)]
  mut last_id : String?
  mut retry_ms : Int32
  max_reconnects : Int32
  sleep : async (Int32) -> Unit
}

///|
/// Create a reconnecting [`SseClient`] over any [`StreamTransport`].
pub fn SseClient::new(
  transport : &StreamTransport,
  url : String,
  headers~ : Array[(String, String)] = [],
  retry_ms~ : Int32 = 3000,
  max_reconnects~ : Int32 = 5,
  sleep? : async (Int32) -> Unit,
) -> SseClient {
  let slp : async (Int32) -> Unit = match sleep {
    Some(f) => f
    None => _ => ()
  }
  {
    transport,
    url,
    headers,
    last_id: None,
    retry_ms,
    max_reconnects,
    sleep: slp,
  }
}

///|
/// The most recent `Last-Event-ID` observed across reconnects.
pub fn SseClient::last_id(self : SseClient) -> String? {
  self.last_id
}

///|
/// The active reconnect backoff delay in milliseconds.
pub fn SseClient::retry_ms(self : SseClient) -> Int32 {
  self.retry_ms
}

///|
/// Build the request envelope carrying `Accept: text/event-stream` and `Last-Event-ID`.
pub fn SseClient::next_request(self : SseClient) -> Request {
  let mut req = Request::new(
    @method.Method::Get,
    self.url,
    headers=self.headers.copy(),
  )
  if req.header("accept") is None {
    req = req.with_header("accept", "text/event-stream")
  }
  match self.last_id {
    Some(id) => req = req.with_header("last-event-id", id)
    None => ()
  }
  req
}

///|
/// Consume SSE events across automatic reconnects until `on_event` returns `false` or
/// `max_reconnects` is exhausted.
pub async fn SseClient::run(
  self : SseClient,
  on_event : (@sse.Event) -> Bool,
) -> Unit {
  let mut reconnects = 0
  for ;; {
    let req = self.next_request()
    let stream = self.transport.round_trip_stream(req)
    let sse = stream.sse()
    let mut keep_going = true
    while sse.next() is Some(ev) {
      match ev.id {
        Some(id) => self.last_id = Some(id)
        None => ()
      }
      match ev.retry {
        Some(ms) if ms >= 0 => self.retry_ms = ms
        _ => ()
      }
      if !on_event(ev) {
        keep_going = false
        break
      }
    }
    sse.close()
    if !keep_going || reconnects >= self.max_reconnects {
      return
    }
    reconnects += 1
    (self.sleep)(self.retry_ms)
  }
}
