// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
test "Config::resolve merges Preset < Config < Flat and Refused implements ErrorClassified" {
  let base = @moonfetch.Config::resolve(redirects=4, headers=[
    ("x-app", "base"),
    ("x-env", "dev"),
  ])
  let eff = @moonfetch.Config::resolve(
    base~,
    http3=true,
    limits=@moonfetch.Limits::new(decompress=1024),
    headers=[("x-env", "prod")],
  )
  assert_eq(eff.redirects, 4)
  assert_true(eff.http3)
  assert_eq(eff.limits.decompress, 1024)
  assert_true(eff.headers.contains(("x-app", "base")))
  assert_true(eff.headers.contains(("x-env", "prod")))

  let err_429 : @moonfetch.Refused = Status(status=429, url="https://a")
  let err_503 : @moonfetch.Refused = Status(status=503, url="https://a")
  let err_lim : @moonfetch.Refused = Exceeded(limit=10, got=11)
  let err_url : @moonfetch.Refused = Url("bad")
  assert_eq(err_429.error_class(), @moonward.ErrorClass::Exceeded)
  assert_eq(err_503.error_class(), @moonward.ErrorClass::Broken)
  assert_eq(err_lim.error_class(), @moonward.ErrorClass::Exceeded)
  assert_eq(err_url.error_class(), @moonward.ErrorClass::Refused)
}

///|
test "decode_body handles gzip, deflate, br, zstd, and halts compression bombs" {
  let payload = @utf8.encode(
    "Hello MoonFetch streaming decompression! ".repeat(8),
  )

  let gz = @gzip.gzip(payload[:])
  let (h1, b1) = @moonfetch.decode_body([("content-encoding", "gzip")], gz)
  assert_eq(b1, payload)
  assert_eq(h1.length(), 0)

  let zl = @zlib.zlib(payload[:])
  let (_, b2) = @moonfetch.decode_body([("content-encoding", "deflate")], zl)
  assert_eq(b2, payload)

  let raw = @deflate.deflate(payload[:])
  let (_, b3) = @moonfetch.decode_body([("content-encoding", "deflate")], raw)
  assert_eq(b3, payload)

  let br = @brotli.brotli(payload[:])
  let (_, b4) = @moonfetch.decode_body([("content-encoding", "br")], br)
  assert_eq(b4, payload)

  let zs = @zstd.zstd(payload[:])
  let (_, b5) = @moonfetch.decode_body([("content-encoding", "zstd")], zs)
  assert_eq(b5, payload)

  // Multi-layer reverse decoding: gzip then zstd
  let layered = @zstd.zstd(gz[:])
  let (_, bl) = @moonfetch.decode_body(
    [("content-encoding", "gzip, zstd")],
    layered,
  )
  assert_eq(bl, payload)

  // Bomb protection: 64 KiB of zeros compressed, limit 4096 bytes
  let zeros = Bytes::make(65536, b'\x00')
  let gz_bomb = @gzip.gzip(zeros[:])
  let mut tripped = false
  ignore(
    @moonfetch.decode_body([("content-encoding", "gzip")], gz_bomb, limit=4096) catch {
      @moonfetch.Refused::Exceeded(limit=4096, ..) => {
        tripped = true
        (h1, b"")
      }
      e => raise e
    },
  )
  assert_true(tripped)
}

///|
async test "Jar isolates Partitioned CHIPS cookies, blocks PSL domains, and round-trips JSON" {
  let jar = @moonfetch.Jar::new()
  let url = @moonurl.Url::decode("https://cdn.example.com/asset")

  // Public suffix rejected via @moonurl/psl
  jar.store(url, ["bad=1; Domain=com", "bad2=2; Domain=co.uk"])
  assert_eq(jar.size(), 0)

  // Partitioned cookies require Secure and isolate by top_site
  jar.store(
    url,
    ["chip=a1; Path=/; Secure; Partitioned"],
    top_site="site-a.example",
  )
  jar.store(
    url,
    ["chip=b2; Path=/; Secure; Partitioned"],
    top_site="site-b.example",
  )
  assert_eq(jar.cookies(url, top_site="site-a.example"), "chip=a1")
  assert_eq(jar.cookies(url, top_site="site-b.example"), "chip=b2")

  // Deterministic JSON snapshot round-trip
  let snap = jar.to_json()
  let restored = @moonfetch.Jar::from_json(snap[:])
  assert_eq(restored.size(), 2)
  assert_eq(restored.cookies(url, top_site="site-a.example"), "chip=a1")
  assert_eq(restored.cookies(url, top_site="site-b.example"), "chip=b2")
}

///|
async test "CachedTransport implements RFC 9111 Vary, 304 revalidation, and unsafe invalidation" {
  let mut calls = 0
  let mut now_ms = 1000000L
  let inner = @moonfetch.MockTransport::new(req => {
    calls += 1
    let enc = req.header("accept-encoding").unwrap_or("identity")
    if req.method_ == @method.Method::Post {
      return {
        status: 200,
        reason: "OK",
        version: "HTTP/1.1",
        headers: [],
        url: req.url,
        body: b"updated",
      }
    }
    if req.header("if-none-match") == Some("\"v1\"") {
      return {
        status: 304,
        reason: "Not Modified",
        version: "HTTP/1.1",
        headers: [("cache-control", "max-age=60"), ("etag", "\"v1\"")],
        url: req.url,
        body: b"",
      }
    }
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [
        ("cache-control", "max-age=10"),
        ("vary", "accept-encoding"),
        ("etag", "\"v1\""),
      ],
      url: req.url,
      body: @utf8.encode("body:" + enc + ":" + calls.to_string()),
    }
  })
  let cache = @moonfetch.CachedTransport::new(inner, cap=16L, ttl_ms=600000L, clock=() =>
    now_ms)
  let tr : &@moonfetch.HttpTransport = cache

  // Two Vary variants stored independently
  let r_gz = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://c.example/doc", headers=[
      ("accept-encoding", "gzip"),
    ]),
  )
  let r_br = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://c.example/doc", headers=[
      ("accept-encoding", "br"),
    ]),
  )
  assert_eq(calls, 2)
  assert_eq(r_gz.text(), "body:gzip:1")
  assert_eq(r_br.text(), "body:br:2")

  // Cache hit within max-age
  now_ms += 5000L
  let r_hit = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://c.example/doc", headers=[
      ("accept-encoding", "gzip"),
    ]),
  )
  assert_eq(calls, 2)
  assert_eq(r_hit.text(), "body:gzip:1")
  assert_eq(r_hit.header("age"), Some("5"))

  // Expire max-age -> conditional revalidation returns 304 and reuses body
  now_ms += 20000L
  let r_reval = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://c.example/doc", headers=[
      ("accept-encoding", "gzip"),
    ]),
  )
  assert_eq(calls, 3)
  assert_eq(r_reval.text(), "body:gzip:1")

  // Unsafe POST invalidates cached entry
  ignore(
    tr.round_trip(
      @moonfetch.Request::new(@method.Method::Post, "https://c.example/doc"),
    ),
  )
  let r_after = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://c.example/doc", headers=[
      ("accept-encoding", "gzip"),
    ]),
  )
  assert_eq(calls, 5)
  assert_eq(r_after.text(), "body:gzip:5")
}

///|
async test "Middleware chain runs header, traceparent, bearer refresh, and signing" {
  let mut token = "old"
  let mut seen_trace = ""
  let mut seen_sig = ""
  let inner = @moonfetch.MockTransport::new(req => {
    seen_trace = req.header("traceparent").unwrap_or("")
    seen_sig = req.header("x-sig").unwrap_or("")
    if req.header("authorization") == Some("Bearer old") {
      return {
        status: 401,
        reason: "Unauthorized",
        version: "HTTP/1.1",
        headers: [],
        url: req.url,
        body: b"expired",
      }
    }
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [],
      url: req.url,
      body: b"ok",
    }
  })
  let tr = @moonfetch.chain(inner, [
    @moonfetch.header_middleware([("x-client", "moonfetch")]),
    @moonfetch.trace_middleware(() => "00-abc-def-01"),
    @moonfetch.bearer_middleware(() => token, refresh=() => {
      token = "fresh"
      token
    }),
    @moonfetch.sign_middleware(req => [("x-sig", req.method_.name())]),
  ])
  let resp = tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://api.example/me"),
  )
  assert_eq(resp.status, 200)
  assert_eq(seen_trace, "00-abc-def-01")
  assert_eq(seen_sig, "GET")
}

///|
async test "WardTransport retries idempotent 503 with Retry-After and refuses unsafe POST retries" {
  let mut calls = 0
  let slept : Array[Int64] = []
  let now_ms = 1000L
  let inner = @moonfetch.MockTransport::new(req => {
    calls += 1
    if calls < 3 {
      return {
        status: 503,
        reason: "Unavailable",
        version: "HTTP/1.1",
        headers: [("retry-after", "2")],
        url: req.url,
        body: b"busy",
      }
    }
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [],
      url: req.url,
      body: b"recovered",
    }
  })
  let ward = @moonfetch.WardTransport::new(
    inner,
    backoff=@moonward.Backoff::new(attempts=4),
    clock=() => now_ms,
    sleep=span => slept.push(span.seconds()),
  )
  let ward_tr : &@moonfetch.HttpTransport = ward
  let r_get = ward_tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://w.example/data"),
  )
  assert_eq(r_get.status, 200)
  assert_eq(r_get.text(), "recovered")
  assert_eq(calls, 3)
  assert_eq(slept, [2L, 2L])

  // Non-idempotent POST without Idempotency-Key MUST NOT retry
  calls = 0
  let r_post = ward_tr.round_trip(
    @moonfetch.Request::new(@method.Method::Post, "https://w.example/charge"),
  )
  assert_eq(r_post.status, 503)
  assert_eq(calls, 1)

  // Non-idempotent POST WITH Idempotency-Key MAY retry
  calls = 0
  let r_idem = ward_tr.round_trip(
    @moonfetch.Request::new(@method.Method::Post, "https://w.example/charge", headers=[
      ("idempotency-key", "k-1"),
    ]),
  )
  assert_eq(r_idem.status, 200)
  assert_eq(calls, 3)

  // Parse Retry-After seconds
  assert_eq(
    @moonfetch.parse_retry_after("5"[:], 0L).map(s => s.seconds()),
    Some(5L),
  )
}

///|
async test "MockRouter matches sequences and CassetteTransport redacts credentials" {
  let router = @moonfetch.MockRouter::new()
  router.sequence(@method.Method::Get, "/items/*", [
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [("set-cookie", "sid=secret")],
      url: "",
      body: b"first",
    },
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [],
      url: "",
      body: b"second",
    },
  ])

  let rec = @moonfetch.CassetteTransport::new(router, mode=Record)
  let rec_tr : &@moonfetch.HttpTransport = rec
  let r1 = rec_tr.round_trip(
    @moonfetch.Request::new(
      @method.Method::Get,
      "https://vcr.example/items/1",
      headers=[
        ("authorization", "Bearer top-secret"),
        ("x-api-key", "sk-live-123"),
        ("accept", "text/plain"),
      ],
    ),
  )
  assert_eq(r1.text(), "first")
  let json = rec.to_json()
  assert_false(json.contains("top-secret"))
  assert_false(json.contains("sk-live-123"))
  assert_false(json.contains("sid=secret"))
  assert_true(json.contains("[REDACTED]"))

  // Replay offline from serialized cassette
  let empty = @moonfetch.MockRouter::new()
  let replay = @moonfetch.CassetteTransport::from_json(
    empty,
    json[:],
    mode=ReplayOnly,
  )
  let replay_tr : &@moonfetch.HttpTransport = replay
  let r2 = replay_tr.round_trip(
    @moonfetch.Request::new(@method.Method::Get, "https://vcr.example/items/1"),
  )
  assert_eq(r2.text(), "first")
  assert_eq(empty.unmatched_count(), 0)
}

///|
async test "download_resumable appends 206 partial and restarts on 200 ETag change" {
  let progress : Array[(Int64, Int64?)] = []
  let mock = @moonfetch.MockTransport::new(req => {
    if req.header("range") == Some("bytes=5-") &&
      req.header("if-range") == Some("\"v1\"") {
      return {
        status: 206,
        reason: "Partial Content",
        version: "HTTP/1.1",
        headers: [("etag", "\"v1\""), ("content-length", "6")],
        url: req.url,
        body: b" world",
      }
    }
    {
      status: 200,
      reason: "OK",
      version: "HTTP/1.1",
      headers: [("etag", "\"v2\""), ("content-length", "9")],
      url: req.url,
      body: b"new-bytes",
    }
  })

  let d1 = @moonfetch.download_resumable(
    mock,
    "https://dl.example/file",
    existing=b"hello",
    etag="\"v1\"",
    on_progress=(got, total) => progress.push((got, total)),
  )
  assert_true(d1.resumed)
  assert_eq(d1.body, b"hello world")
  assert_eq(d1.fetched, 6L)
  assert_eq(progress[0], (11L, Some(11L)))

  // ETag changed -> server returns 200 -> restart cleanly
  let d2 = @moonfetch.download_resumable(
    mock,
    "https://dl.example/file",
    existing=b"hello",
    etag="\"v0\"",
  )
  assert_false(d2.resumed)
  assert_eq(d2.body, b"new-bytes")
}
