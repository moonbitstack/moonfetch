// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Incremental Server-Sent Events reader layered over a [`Stream`].
pub struct SseStream {
  priv stream : Stream
  priv parser : @sse.Parser
  priv buf : Array[@sse.Event]
  priv mut pos : Int32
  priv mut done : Bool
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
