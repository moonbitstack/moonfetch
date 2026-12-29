// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// What moonfetch itself refuses. Errors from below pass through as they are: a socket that
/// will not connect, a TLS alert, a response that does not parse.
#derive(Eq, Debug)
pub(all) suberror Refused {
  /// `checked` on a 4xx or 5xx response.
  Status(status~ : Int32, url~ : String)
  /// More redirects than allowed.
  Redirects(limit~ : Int32)
  /// The server reset the stream, or went away before answering it, with an HTTP/2 error code
  /// (RFC 9113 §7).
  Reset(code~ : Int32)
  /// The exchange, redirects included, took longer than `limit` milliseconds.
  Timeout(limit~ : Int32)
  /// A URL that does not parse, or names a scheme other than http and https.
  Url(String)
  /// The response body passed `limit`, found while reading.
  Exceeded(limit~ : Int32, got~ : Int32)
  /// The proxy refused the tunnel, or does not speak what it was asked for.
  Proxy(String)
}

///|
pub extend Refused with Eq::{equal, not_equal}

///|
pub extend Refused with Debug::{to_repr}

///|
pub impl Show for Refused with fn output(self, logger) {
  match self {
    Status(status~, url~) => logger.write_string("\{url} answered \{status}")
    Redirects(limit~) => logger.write_string("more than \{limit} redirects")
    Reset(code~) =>
      logger.write_string("stream reset with HTTP/2 error \{code}")
    Timeout(limit~) => logger.write_string("no answer within \{limit} ms")
    Url(why) => logger.write_string("bad URL: \{why}")
    Exceeded(limit~, got~) =>
      logger.write_string("body over \{limit} octets: \{got} so far")
    Proxy(why) => logger.write_string("proxy: \{why}")
  }
}

///|
pub extend Refused with Show::{output, to_string}

///|
pub impl @moonward.ErrorClassified for Refused with fn error_class(self) {
  match self {
    Status(status~, ..) => @moonward.ErrorClass::of_http_status(status)
    Redirects(..) | Url(_) | Proxy(_) => @moonward.ErrorClass::Refused
    Exceeded(..) => @moonward.ErrorClass::Exceeded
    Reset(..) | Timeout(..) => @moonward.ErrorClass::Broken
  }
}

///|
pub extend Refused with @moonward.ErrorClassified::{error_class}

///|
/// A response, read whole. Header names are lower case, as HTTP/2 writes them, and keep the
/// order they arrived in.
#derive(Eq, Debug)
pub(all) struct Response {
  status : Int32
  reason : String
  version : String
  headers : Array[(String, String)]
  /// The URL that answered, after any redirects.
  url : String
  body : Bytes
}

///|
pub extend Response with Eq::{equal, not_equal}

///|
pub extend Response with Debug::{to_repr}

///|
/// The first value of the header `name`, matched without regard to case.
pub fn Response::header(self : Response, name : StringView) -> String? {
  let want = name.to_owned().to_lower()
  for pair in self.headers {
    if pair.0 == want {
      return Some(pair.1)
    }
  }
  None
}

///|
/// Every value of the header `name`, in order: what `set-cookie` needs.
pub fn Response::values(self : Response, name : StringView) -> Array[String] {
  let want = name.to_owned().to_lower()
  self.headers.filter(pair => pair.0 == want).map(pair => pair.1)
}

///|
/// The body as UTF-8 text; a malformed sequence reads as U+FFFD.
pub fn Response::text(self : Response) -> String {
  @utf8.decode_lossy(self.body[:])
}

///|
/// The body parsed as JSON, in the strict reading of RFC 8259: no comment, no trailing comma,
/// and nothing after the one value.
pub fn Response::json(self : Response) -> Json raise @moonjson.Refused {
  @moonjson.loads(self.text(), flavor=@moonjson.strict)
}

///|
/// Whether the status is 2xx.
pub fn Response::is_success(self : Response) -> Bool {
  self.status is (200..<300)
}

///|
/// The response itself, or `Status` for a 4xx or 5xx, as reqwest's `error_for_status` does.
pub fn Response::checked(self : Response) -> Response raise Refused {
  if self.status is (400..<600) {
    raise Status(status=self.status, url=self.url)
  }
  self
}

///|
/// Decode a buffered `text/event-stream` response body into SSE events.
pub fn Response::sse(self : Response) -> Array[@sse.Event] {
  let p = @sse.Parser::new()
  let out : Array[@sse.Event] = []
  for ev in p.push_bytes(self.body[:]) {
    out.push(ev)
  }
  for ev in p.finish() {
    out.push(ev)
  }
  out
}
