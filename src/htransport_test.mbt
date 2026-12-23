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
