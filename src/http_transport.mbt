// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Unified HTTP request envelope for [`HttpTransport`].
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
/// Open HTTP client transport contract shared across client protocols (`moonmcp`,
/// `moona2a`, `moonconsul`, `moonmuse`, `moontel`, `mooneval`).
pub(open) trait HttpTransport {
  async fn round_trip(Self, Request) -> Response
}

///|
/// In-memory mock [`HttpTransport`] for deterministic zero-network tests.
pub struct MockTransport {
  priv handler : async (Request) -> Response
}

///|
/// Create a [`MockTransport`] from an async handler.
pub fn MockTransport::new(
  handler : async (Request) -> Response,
) -> MockTransport {
  { handler, }
}

///|
pub impl HttpTransport for MockTransport with fn round_trip(self, req) {
  (self.handler)(req)
}

///|
fn has_no_store(headers : Array[(String, String)]) -> Bool {
  for pair in headers {
    if pair.0.to_lower() == "cache-control" &&
      pair.1.to_lower().contains("no-store") {
      return true
    }
  }
  false
}

///|
/// Caching [`HttpTransport`] decorator backed by `@moonkart.Cache` (LRU + TTL).
///
/// Only caches `GET` requests that return status `200` and do not carry
/// `Cache-Control: no-store` on either request or response.
pub struct CachedTransport {
  priv inner : &HttpTransport
  priv cache : @moonkart.Cache[String, Response]
}

///|
/// Wrap `inner` with an in-memory LRU + TTL response cache.
pub fn CachedTransport::new(
  inner : &HttpTransport,
  cap~ : Int64 = 128L,
  ttl_ms~ : Int64 = 60000L,
  clock? : () -> Int64,
) -> CachedTransport {
  {
    inner,
    cache: @moonkart.lru_cache(cap~, clock?, expiry=@moonkart.ttl(ttl_ms)),
  }
}

///|
/// Invalidate all cached responses.
pub fn CachedTransport::invalidate_all(self : CachedTransport) -> Unit {
  self.cache.invalidate_all()
}

///|
/// Number of currently cached entries.
pub fn CachedTransport::size(self : CachedTransport) -> Int64 {
  self.cache.size()
}

///|
pub impl HttpTransport for CachedTransport with fn round_trip(self, req) {
  let cacheable_req = req.method_ == @method.Method::Get &&
    !has_no_store(req.headers)
  if cacheable_req {
    match self.cache.get(req.url) {
      Some(hit) => return hit
      None => ()
    }
  }
  let resp = self.inner.round_trip(req)
  if cacheable_req && resp.status == 200 && !has_no_store(resp.headers) {
    self.cache.set(req.url, resp)
  }
  resp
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
