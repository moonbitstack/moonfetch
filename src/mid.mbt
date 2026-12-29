// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// A Kleisli middleware transforming one [`HttpTransport`] into another.
pub(all) struct Middleware {
  wrap : (&HttpTransport) -> &HttpTransport
}

///|
/// Construct a [`Middleware`] from a transport decorator function.
pub fn Middleware::new(wrap : (&HttpTransport) -> &HttpTransport) -> Middleware {
  { wrap, }
}

///|
/// Construct a [`Middleware`] from an async interceptor `(Request, next) -> Response`.
pub fn Middleware::of(
  handler : async (Request, &HttpTransport) -> Response,
) -> Middleware {
  {
    wrap: next => {
      let layer : FnTransport = { inner: next, handler, }
      layer
    },
  }
}

///|
priv struct FnTransport {
  inner : &HttpTransport
  handler : async (Request, &HttpTransport) -> Response
}

///|
impl HttpTransport for FnTransport with fn round_trip(self, req) {
  (self.handler)(req, self.inner)
}

///|
/// Apply a list of middlewares in declaration order (first middleware runs outermost).
pub fn chain(
  transport : &HttpTransport,
  middlewares : ArrayView[Middleware],
) -> &HttpTransport {
  let mut cur = transport
  for i = middlewares.length() - 1; i >= 0; i = i - 1 {
    cur = (middlewares[i].wrap)(cur)
  }
  cur
}

///|
/// Inject default headers on every request without overriding headers already present.
pub fn header_middleware(headers : Array[(String, String)]) -> Middleware {
  Middleware::of((req, next) => {
    let mut cur = req
    for pair in headers {
      if cur.header(pair.0) is None {
        cur = cur.with_header(pair.0, pair.1)
      }
    }
    next.round_trip(cur)
  })
}

///|
/// Inject a W3C `traceparent` header when absent, using the caller's span generator.
pub fn trace_middleware(make_traceparent : () -> String) -> Middleware {
  Middleware::of((req, next) => {
    let cur = match req.header("traceparent") {
      Some(_) => req
      None => req.with_header("traceparent", make_traceparent())
    }
    next.round_trip(cur)
  })
}

///|
/// Attach a Bearer token and refresh once on `401 Unauthorized`.
pub fn bearer_middleware(
  token : () -> String,
  refresh? : async () -> String,
) -> Middleware {
  Middleware::of((req, next) => {
    let initial = req.with_header("authorization", "Bearer \{token()}")
    let resp = next.round_trip(initial)
    match (resp.status, refresh) {
      (401, Some(reload)) => {
        let fresh = reload()
        next.round_trip(req.with_header("authorization", "Bearer \{fresh}"))
      }
      _ => resp
    }
  })
}

///|
/// Sign each outgoing request before forwarding it down the transport chain.
pub fn sign_middleware(
  signer : (Request) -> Array[(String, String)],
) -> Middleware {
  Middleware::of((req, next) => {
    let mut cur = req
    for pair in signer(req) {
      cur = cur.with_header(pair.0, pair.1)
    }
    next.round_trip(cur)
  })
}
