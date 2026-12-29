// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Unified HTTP request envelope for [`HttpTransport`] and [`StreamTransport`].
pub(all) struct Request {
  method_ : @method.Method
  url : String
  query : Array[(String, String)]
  headers : Array[(String, String)]
  body : Body
  timeout : Int32?
  redirects : Int32?
}

///|
/// Construct a [`Request`].
pub fn Request::new(
  method_ : @method.Method,
  url : String,
  query~ : Array[(String, String)] = [],
  headers~ : Array[(String, String)] = [],
  body~ : Body = Empty,
  timeout? : Int32,
  redirects? : Int32,
) -> Request {
  { method_, url, query, headers, body, timeout, redirects, }
}

///|
/// Return the first header value matching `name` case-insensitively.
pub fn Request::header(self : Request, name : StringView) -> String? {
  let want = name.to_owned().to_lower()
  for pair in self.headers {
    if pair.0.to_lower() == want {
      return Some(pair.1)
    }
  }
  None
}

///|
/// Return a copy of this request with `name: value` replacing any existing header of `name`.
pub fn Request::with_header(
  self : Request,
  name : String,
  value : String,
) -> Request {
  let want = name.to_lower()
  let out : Array[(String, String)] = []
  let mut placed = false
  for pair in self.headers {
    if pair.0.to_lower() == want {
      if !placed {
        out.push((want, value))
        placed = true
      }
    } else {
      out.push(pair)
    }
  }
  if !placed {
    out.push((want, value))
  }
  { ..self, headers: out, }
}

///|
/// Return a copy of this request without the named header(s).
pub fn Request::without_header(self : Request, name : StringView) -> Request {
  let want = name.to_owned().to_lower()
  let out = self.headers.filter(pair => pair.0.to_lower() != want)
  { ..self, headers: out, }
}

///|
/// Open buffered HTTP client transport contract shared across client protocols (`moonmcp`,
/// `moona2a`, `moonconsul`, `moonmuse`, `moontel`, `mooneval`).
pub(open) trait HttpTransport {
  async fn round_trip(Self, Request) -> Response
}

///|
/// A piece of a response body as it arrives.
pub(all) enum Chunk {
  Data(Bytes)
  /// The body is over; the trailers are those the server sent, empty when it sent none.
  End(Array[(String, String)])
}

///|
/// How much is read from a connection at once: a TLS record's worth.
let chunk : Int32 = 16384

///|
/// Open streaming HTTP client transport contract for SSE, large downloads, and incremental bodies.
pub(open) trait StreamTransport {
  async fn round_trip_stream(Self, Request) -> Stream
}
