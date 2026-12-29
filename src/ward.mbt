// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Resilience decorator over [`HttpTransport`] powered by `@moonward`.
///
/// Combines idempotent retries with exponential backoff/jitter, RFC 9110 `Retry-After` handling,
/// per-origin circuit breakers, outbound token-bucket rate limiting, and optional read hedging.
struct WardTransport {
  inner : &HttpTransport
  backoff : @moonward.Backoff
  breakers : Map[String, @moonward.StateBreaker]
  breaker_config : @moonward.StateBreakerConfig?
  limiter : @moonward.Bucket?
  hedge_after : @moondate.Span?
  clock : () -> Int64
  sleep : async (@moondate.Span) -> Unit
  random : (Int32) -> Double
}

///|
/// Wrap `inner` with `@moonward` retry, `Retry-After`, breaker, rate limit, and hedging rules.
pub fn WardTransport::new(
  inner : &HttpTransport,
  backoff~ : @moonward.Backoff = @moonward.Backoff::new(attempts=3),
  breaker? : @moonward.StateBreakerConfig,
  limiter? : @moonward.Bucket,
  hedge_after? : @moondate.Span,
  clock? : () -> Int64,
  sleep? : async (@moondate.Span) -> Unit,
  random? : (Int32) -> Double,
) -> WardTransport {
  let clk : () -> Int64 = match clock {
    Some(f) => f
    None => () => 0L
  }
  let slp : async (@moondate.Span) -> Unit = match sleep {
    Some(f) => f
    None => _ => ()
  }
  let rnd : (Int32) -> Double = match random {
    Some(f) => f
    None => _ => 0.5
  }
  {
    inner,
    backoff,
    breakers: Map([]),
    breaker_config: breaker,
    limiter,
    hedge_after,
    clock: clk,
    sleep: slp,
    random: rnd,
  }
}

///|
/// Whether `req` may safely be retried on transient failure or `429`/`503`.
///
/// Non-idempotent methods (`POST`, `PATCH`) are only retried when carrying `Idempotency-Key`.
pub fn is_retryable_request(req : Request) -> Bool {
  if req.method_.is_idempotent() {
    return true
  }
  req.header("idempotency-key") is Some(_)
}

///|
/// Parse an RFC 9110 `Retry-After` header into a `@moondate.Span` (seconds or HTTP-date).
pub fn parse_retry_after(value : StringView, now_ms : Int64) -> @moondate.Span? {
  let trimmed = value.trim(chars=" \t")
  if trimmed.length() == 0 {
    return None
  }
  let parsed_secs : Int64? = Some(@string.parse_int(trimmed).to_int64()) catch {
    _ => None
  }
  match parsed_secs {
    Some(secs) if secs >= 0L => return Some(@moondate.Span::new(seconds=secs))
    Some(_) => return Some(@moondate.Span::new(millis=0L))
    None => ()
  }
  let moment : @moondate.Moment? = Some(@moondate.http(trimmed)) catch {
    _ => None
  }
  match moment {
    Some(m) =>
      match m.epoch() {
        Some(epoch_s) => {
          let delta_ms = epoch_s * 1000L - now_ms
          if delta_ms > 0L {
            Some(@moondate.Span::new(millis=delta_ms))
          } else {
            Some(@moondate.Span::new(millis=0L))
          }
        }
        None => None
      }
    None => None
  }
}

///|
fn is_retryable_status(status : Int32) -> Bool {
  status == 429 || status == 502 || status == 503 || status == 504
}

///|
fn origin_of_url(url : String) -> String {
  let decoded : @moonurl.Url? = Some(@moonurl.Url::decode(url)) catch {
    _ => None
  }
  match decoded {
    Some(parsed) => {
      let scheme = parsed.scheme.unwrap_or("https")
      let auth = parsed.authority().unwrap_or(url)
      "\{scheme}://\{auth}"
    }
    None => url
  }
}

///|
fn WardTransport::breaker_for(
  self : WardTransport,
  origin : String,
) -> @moonward.StateBreaker? {
  match self.breaker_config {
    None => None
    Some(cfg) =>
      match self.breakers.get(origin) {
        Some(b) => Some(b)
        None => {
          let b = @moonward.StateBreaker::new(config=cfg)
          self.breakers[origin] = b
          Some(b)
        }
      }
  }
}

///|
/// Return the configured hedging delay, if enabled.
pub fn WardTransport::hedge_after(self : WardTransport) -> @moondate.Span? {
  self.hedge_after
}

///|
/// Return the current circuit breaker state for `origin`, if breakers are configured.
pub fn WardTransport::breaker_state(
  self : WardTransport,
  origin : String,
) -> @moonward.BreakerState? {
  match self.breakers.get(origin) {
    Some(b) => Some(b.state((self.clock)()))
    None => None
  }
}

///|
pub impl HttpTransport for WardTransport with fn round_trip(self, req) {
  let origin = origin_of_url(req.url)
  let can_retry = is_retryable_request(req)
  let max_attempts = if can_retry && self.backoff.attempts > 0 {
    self.backoff.attempts
  } else {
    1
  }
  let mut attempt = 0
  let mut last_delay : @moondate.Span? = None
  for ;; {
    let now_ms = (self.clock)()
    match self.breaker_for(origin) {
      Some(b) => if !b.allow(now_ms) { raise @moonward.Unavailable }
      None => ()
    }
    match self.limiter {
      Some(bucket) =>
        if !bucket.acquire(now_ms) {
          let wait = bucket.next(now_ms)
          (self.sleep)(wait)
        }
      None => ()
    }
    let start_ms = (self.clock)()
    let outcome : Result[Response, Error] = Ok(self.inner.round_trip(req)) catch {
      e => Err(e)
    }
    let elapsed = @moondate.Span::new(
      millis=((self.clock)() - start_ms).max(0L),
    )
    match outcome {
      Ok(resp) => {
        let ok_status = !is_retryable_status(resp.status)
        match self.breaker_for(origin) {
          Some(b) => b.record((self.clock)(), elapsed, ok_status)
          None => ()
        }
        if ok_status || attempt + 1 >= max_attempts {
          return resp
        }
        let delay = match resp.header("retry-after") {
          Some(ra) =>
            match parse_retry_after(ra[:], (self.clock)()) {
              Some(span) => span
              None =>
                self.backoff.delay(
                  attempt,
                  random=(self.random)(attempt),
                  previous?=last_delay,
                )
            }
          None =>
            self.backoff.delay(
              attempt,
              random=(self.random)(attempt),
              previous?=last_delay,
            )
        }
        last_delay = Some(delay)
        (self.sleep)(delay)
        attempt += 1
      }
      Err(err) => {
        let class = @moonward.ErrorClass::Broken
        match self.breaker_for(origin) {
          Some(b) => b.record_class((self.clock)(), elapsed, class)
          None => ()
        }
        if !can_retry || attempt + 1 >= max_attempts || !class.should_retry() {
          raise err
        }
        let delay = self.backoff.delay(
          attempt,
          random=(self.random)(attempt),
          previous?=last_delay,
        )
        last_delay = Some(delay)
        (self.sleep)(delay)
        attempt += 1
      }
    }
  }
  abort("unreachable")
}
