// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
async test "MockTransport and CachedTransport obey TTL, no-store, and GET-only caching" {
  let mut hits = 0
  let mut now_ms = 1000L
  let inner = @moonfetch.MockTransport::new(req => {
    hits += 1
    let headers : Array[(String, String)] = if req.url.contains("nostore") {
      [("cache-control", "no-store")]
    } else {
      []
    }
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers,
      url: req.url,
      body: @utf8.encode("hit-" + hits.to_string()),
    }
  })
  let cached = @moonfetch.CachedTransport::new(inner, cap=16L, ttl_ms=5000L, clock=() =>
    now_ms)
  let transport : &@moonfetch.HttpTransport = cached

  let r1 = transport.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://example.com/a"),
  )
  let r2 = transport.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://example.com/a"),
  )
  assert_eq(hits, 1)
  assert_eq(r1.body, r2.body)
  assert_eq(cached.size(), 1L)

  // Advance clock past TTL -> cache miss
  now_ms = 7000L
  let r3 = transport.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://example.com/a"),
  )
  assert_eq(hits, 2)
  assert_eq(r3.text(), "hit-2")

  // POST is never cached
  ignore(
    transport.round_trip(
      @moonfetch.Request::new(@method.Method::Post, "https://example.com/a"),
    ),
  )
  assert_eq(hits, 3)

  // Request or response Cache-Control: no-store bypasses cache
  ignore(
    transport.round_trip(
      @moonfetch.Request::new(@method.Method::Get, "https://example.com/b", headers=[
        ("Cache-Control", "no-store"),
      ]),
    ),
  )
  ignore(
    transport.round_trip(
      @moonfetch.Request::new(
        @method.Method::Get,
        "https://example.com/nostore",
      ),
    ),
  )
  ignore(
    transport.round_trip(
      @moonfetch.Request::new(
        @method.Method::Get,
        "https://example.com/nostore",
      ),
    ),
  )
  assert_eq(hits, 6)
}

///|
test "Response::sse decodes multi-event UTF-8 stream" {
  let resp : @moonfetch.Response = {
    status: 200,
    reason: "OK",
    version: "HTTP/1.1",
    headers: [("content-type", "text/event-stream")],
    url: "https://example.com/events",
    body: @utf8.encode("id: 1\ndata: hello\n\nevent: done\ndata: 你好\n\n"),
  }
  let events = resp.sse()
  assert_eq(events.length(), 2)
  assert_eq(events[0].id, Some("1"))
  assert_eq(events[0].data, "hello")
  assert_eq(events[1].kind, Some("done"))
  assert_eq(events[1].data, "你好")
}

///|
async test "Client::new(transport=...) dispatches through custom MockTransport and CachedTransport" {
  let mut calls = 0
  let mock = @moonfetch.MockTransport::new(req => {
    calls += 1
    if req.url == "https://api.example/old" {
      return {
        status: 302,
        reason: "Found",
        version: "HTTP/1.1",
        headers: [("location", "/v1/items?page=2")],
        url: req.url,
        body: b"",
      }
    }
    let auth = req.headers
      .iter()
      .find_first(h => h.0 == "authorization")
      .map(h => h.1)
      .unwrap_or("")
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [("x-auth-echo", auth)],
      url: req.url,
      body: @utf8.encode("ok:" + req.url + ":" + calls.to_string()),
    }
  })
  let cached = @moonfetch.CachedTransport::new(mock, cap=16L, ttl_ms=60000L)
  let client = @moonfetch.Client::new(
    base_url="https://api.example",
    headers=[("authorization", "Bearer tok")],
    transport=cached,
  )
  defer client.close()

  // Follows 302 redirect and preserves same-origin headers over injected transport
  let r1 = client.get("/old")
  assert_eq(r1.status, 200)
  assert_eq(r1.header("x-auth-echo"), Some("Bearer tok"))
  assert_eq(r1.text(), "ok:https://api.example/v1/items?page=2:2")

  // Second GET hits CachedTransport without invoking mock again
  let r2 = client.get("/v1/items", query=[("page", "2")])
  assert_eq(r2.text(), "ok:https://api.example/v1/items?page=2:2")
  assert_eq(calls, 2)
}
