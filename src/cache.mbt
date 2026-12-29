// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// One RFC 9111 cached response variant stored under its request URI.
priv struct StoredEntry {
  entry : @cache.Entry
  response : Response
}

///|
/// Full RFC 9111 HTTP caching decorator backed by `@moonhttp/cache` and `@moonkart`.
///
/// Supports `Cache-Control` directives, `Vary` multi-variant matching, conditional revalidation
/// (`If-None-Match` / `If-Modified-Since` and `304 Not Modified` header refresh), `Age`
/// computation, `stale-if-error`, and automatic invalidation on unsafe methods.
struct CachedTransport {
  inner : &HttpTransport
  cache : @moonkart.Cache[String, Array[StoredEntry]]
  clock : () -> Int64
  shared : Bool
}

///|
/// Wrap `inner` with an RFC 9111 LRU + TTL HTTP cache.
///
/// `clock` returns milliseconds since the Unix epoch when injected for deterministic tests.
pub fn CachedTransport::new(
  inner : &HttpTransport,
  cap~ : Int64 = 128L,
  ttl_ms~ : Int64 = 60000L,
  clock? : () -> Int64,
  shared~ : Bool = false,
) -> CachedTransport {
  let clk : () -> Int64 = match clock {
    Some(f) => f
    None => () => 0L
  }
  {
    inner,
    cache: @moonkart.lru_cache(cap~, clock?, expiry=@moonkart.ttl(ttl_ms)),
    clock: clk,
    shared,
  }
}

///|
/// Invalidate all cached entries.
pub fn CachedTransport::invalidate_all(self : CachedTransport) -> Unit {
  self.cache.invalidate_all()
}

///|
/// Number of distinct URIs currently cached.
pub fn CachedTransport::size(self : CachedTransport) -> Int64 {
  self.cache.size()
}

///|
fn moment_of_ms(ms : Int64) -> @moondate.Moment {
  @moondate.Moment::of_epoch(ms / 1000L)
}

///|
fn cache_key(req : Request) -> String {
  req.url
}

///|
fn is_unsafe_method(verb : @method.Method) -> Bool {
  match verb {
    Get | Head | Options => false
    _ => true
  }
}

///|
fn header_has(headers : Array[(String, String)], name : String) -> Bool {
  let want = name.to_lower()
  for pair in headers {
    if pair.0.to_lower() == want {
      return true
    }
  }
  false
}

///|
fn with_aged_header(
  resp : Response,
  entry : @cache.Entry,
  now : @moondate.Moment,
) -> Response {
  let (age_name, age_val) = entry.aged(now~)
  let out : Array[(String, String)] = []
  let mut replaced = false
  for pair in resp.headers {
    if pair.0.to_lower() == age_name {
      if !replaced {
        out.push((age_name, age_val))
        replaced = true
      }
    } else {
      out.push(pair)
    }
  }
  if !replaced {
    out.push((age_name, age_val))
  }
  { ..resp, headers: out, }
}

///|
fn merge_304_headers(
  cached : Array[(String, String)],
  fresh : Array[(String, String)],
) -> Array[(String, String)] {
  let out = cached.copy()
  for pair in fresh {
    let lower = pair.0.to_lower()
    if lower == "content-length" || lower == "content-encoding" {
      continue
    }
    let mut updated = false
    for i in 0..<out.length() {
      if out[i].0.to_lower() == lower {
        out[i] = (lower, pair.1)
        updated = true
        break
      }
    }
    if !updated {
      out.push((lower, pair.1))
    }
  }
  out
}

///|
fn can_serve_stale_on_error(
  entry : @cache.Entry,
  now : @moondate.Moment,
  shared : Bool,
) -> Bool {
  match entry.control.stale_if_error {
    None => false
    Some(window) =>
      match entry.lifetime(shared~) {
        None => false
        Some(life) => entry.current_age(now~) <= life + window
      }
  }
}

///|
fn CachedTransport::store_variant(
  self : CachedTransport,
  key : String,
  stored : StoredEntry,
) -> Unit {
  let list = match self.cache.get(key) {
    Some(existing) => existing.copy()
    None => []
  }
  let mut replaced = false
  for i in 0..<list.length() {
    if list[i].entry.vary == stored.entry.vary &&
      list[i].entry.selects == stored.entry.selects {
      list[i] = stored
      replaced = true
      break
    }
  }
  if !replaced {
    list.push(stored)
  }
  self.cache.set(key, list)
}

///|
fn CachedTransport::match_variant(
  self : CachedTransport,
  key : String,
  presented : Array[(String, String)],
) -> StoredEntry? {
  match self.cache.get(key) {
    None => None
    Some(list) => {
      for item in list {
        if item.entry.vary_matches(presented[:]) {
          return Some(item)
        }
      }
      None
    }
  }
}

///|
pub impl HttpTransport for CachedTransport with fn round_trip(self, req) {
  let key = cache_key(req)
  if is_unsafe_method(req.method_) {
    ignore(self.cache.invalidate(key))
    return self.inner.round_trip(req)
  }
  let req_ctrl = @cache.Control::of(req.headers[:])
  let now_ms = (self.clock)()
  let now = moment_of_ms(now_ms)
  let candidate = if req.method_ == @method.Method::Get && !req_ctrl.no_store {
    self.match_variant(key, req.headers)
  } else {
    None
  }
  let mut to_send = req
  match candidate {
    Some(hit) =>
      match
        hit.entry.verdict(
          request=req_ctrl,
          presented=req.headers[:],
          now~,
          shared=self.shared,
          connected=true,
        ) {
        @cache.Verdict::Serve =>
          return with_aged_header(hit.response, hit.entry, now)
        @cache.Verdict::Validate => {
          let no_explicit_freshness = hit.entry.lifetime(shared=self.shared)
            is None &&
            !hit.entry.control.no_cache &&
            !req_ctrl.no_cache
          if no_explicit_freshness && !hit.entry.control.must_revalidate {
            return with_aged_header(hit.response, hit.entry, now)
          }
          for pair in hit.entry.conditional() {
            if !header_has(to_send.headers, pair.0) {
              to_send = to_send.with_header(pair.0, pair.1)
            }
          }
        }
        @cache.Verdict::Miss => {
          let no_explicit_freshness = hit.entry.lifetime(shared=self.shared)
            is None &&
            !hit.entry.control.no_cache &&
            !req_ctrl.no_cache
          if no_explicit_freshness && !hit.entry.control.must_revalidate {
            return with_aged_header(hit.response, hit.entry, now)
          }
        }
      }
    None => ()
  }
  let sent_ms = (self.clock)()
  let sent = moment_of_ms(sent_ms)
  let resp = self.inner.round_trip(to_send) catch {
    e =>
      match candidate {
        Some(hit) if can_serve_stale_on_error(hit.entry, sent, self.shared) =>
          return with_aged_header(hit.response, hit.entry, sent)
        _ => raise e
      }
  }
  let recv_ms = (self.clock)()
  let received = moment_of_ms(recv_ms)
  if resp.status == 304 {
    match candidate {
      Some(hit) => {
        let fresh_entry = hit.entry.freshened(
          headers=resp.headers[:],
          received~,
        )
        let merged_resp : Response = {
          ..hit.response,
          headers: merge_304_headers(hit.response.headers, resp.headers),
        }
        if fresh_entry.storable(
            verb=req.method_,
            request=req_ctrl,
            shared=self.shared,
          ) {
          self.store_variant(key, { entry: fresh_entry, response: merged_resp, })
        }
        return with_aged_header(merged_resp, fresh_entry, received)
      }
      None => return resp
    }
  }
  if resp.status >= 500 {
    match candidate {
      Some(hit) if can_serve_stale_on_error(hit.entry, received, self.shared) =>
        return with_aged_header(hit.response, hit.entry, received)
      _ => ()
    }
  }
  if req.method_ == @method.Method::Get {
    let entry = @cache.Entry::read(
      status=resp.status,
      headers=resp.headers[:],
      request=req.headers[:],
      sent~,
      received~,
    )
    if entry.storable(
        verb=req.method_,
        request=req_ctrl,
        shared=self.shared,
        authorized=header_has(req.headers, "authorization"),
      ) {
      self.store_variant(key, { entry, response: resp, })
    }
  }
  resp
}
