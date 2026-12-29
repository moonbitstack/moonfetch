// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// In-memory mock [`HttpTransport`] for deterministic zero-network tests.
struct MockTransport {
  handler : async (Request) -> Response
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
priv struct Route {
  verb : @method.Method
  pattern : String
  prefix : Bool
  replies : Array[Response]
  mut next : Int32
  fault : Error?
}

///|
/// Programmable in-memory HTTP router supporting method+path matching, sequential replies,
/// and deterministic fault injection.
struct MockRouter {
  routes : Array[Route]
  mut unmatched : Int32
}

///|
/// Create an empty [`MockRouter`].
pub fn MockRouter::new() -> MockRouter {
  { routes: [], unmatched: 0, }
}

///|
/// Number of requests that matched no registered route.
pub fn MockRouter::unmatched_count(self : MockRouter) -> Int32 {
  self.unmatched
}

///|
/// Register a route responding with a single `response` (supports trailing `*` prefix matching).
pub fn MockRouter::on(
  self : MockRouter,
  verb : @method.Method,
  pattern : String,
  response : Response,
) -> Unit {
  self.sequence(verb, pattern, [response])
}

///|
/// Register a route returning `replies` in sequence (last reply repeats when exhausted).
pub fn MockRouter::sequence(
  self : MockRouter,
  verb : @method.Method,
  pattern : String,
  replies : Array[Response],
) -> Unit {
  let (clean, prefix) = match pattern.strip_suffix("*") {
    Some(p) => (p.to_owned(), true)
    None => (pattern, false)
  }
  self.routes.push({
    verb,
    pattern: clean,
    prefix,
    replies,
    next: 0,
    fault: None,
  })
}

///|
/// Register a route that raises `error` when matched.
pub fn MockRouter::fault(
  self : MockRouter,
  verb : @method.Method,
  pattern : String,
  error : Error,
) -> Unit {
  let (clean, prefix) = match pattern.strip_suffix("*") {
    Some(p) => (p.to_owned(), true)
    None => (pattern, false)
  }
  self.routes.push({
    verb,
    pattern: clean,
    prefix,
    replies: [],
    next: 0,
    fault: Some(error),
  })
}

///|
fn route_matches(route : Route, verb : @method.Method, url : String) -> Bool {
  if route.verb != verb {
    return false
  }
  let parsed : @moonurl.Url? = Some(@moonurl.Url::decode(url)) catch {
    _ => None
  }
  let target = match parsed {
    Some(u) => if u.path == "" { "/" } else { u.path }
    None => url
  }
  if route.prefix {
    target.has_prefix(route.pattern) || url.has_prefix(route.pattern)
  } else {
    target == route.pattern || url == route.pattern
  }
}

///|
pub impl HttpTransport for MockRouter with fn round_trip(self, req) {
  for route in self.routes {
    if route_matches(route, req.method_, req.url) {
      match route.fault {
        Some(err) => raise err
        None => ()
      }
      if route.replies.length() == 0 {
        raise Status(status=404, url=req.url)
      }
      let idx = if route.next < route.replies.length() {
        route.next
      } else {
        route.replies.length() - 1
      }
      route.next += 1
      return { ..route.replies[idx], url: req.url, }
    }
  }
  self.unmatched += 1
  {
    status: 404,
    reason: "Not Found",
    version: "HTTP/1.1",
    headers: [],
    url: req.url,
    body: @utf8.encode("unmatched: \{req.method_.name()} \{req.url}"),
  }
}
