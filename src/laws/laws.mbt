///|
/// Clamp an HTTP client redirect cap to `[0, 50]`.
pub fn clamp_max_redirects(
  n : Int32,
) -> Int32 where {
  proof_ensure: r => valid_max_redirects(r),
} {
  if n < 0 {
    0
  } else if n > 50 {
    50
  } else {
    n
  }
}

///|
/// Compute the remaining response body byte limit.
pub fn remaining_body_limit(
  read : Int32,
  limit : Int32,
) -> Int32 where {
  proof_require: read >= 0 && limit >= 0 && read <= limit,
  proof_ensure: r => r >= 0 && read + r == limit,
} {
  limit - read
}

///|
/// Verify that a request timeout lies in `[0, 3600000]` milliseconds.
pub fn valid_timeout_ms(
  ms : Int32,
) -> Bool where {
  proof_require: ms >= 0 && ms <= 3600000,
  proof_ensure: r => r,
} {
  ms >= 0 && ms <= 3600000
}

///|
/// Cross-origin redirects must strip both `Authorization` and `Cookie` headers.
pub fn strip_sensitive_cross_origin(
  same_origin : Bool,
  has_auth : Bool,
  has_cookie : Bool,
) -> Bool where {
  proof_ensure: r => same_origin || !r,
} {
  if same_origin {
    has_auth || has_cookie
  } else {
    false
  }
}

///|
/// Non-idempotent requests without an `Idempotency-Key` are attempted at most once.
pub fn retry_attempts_bound(
  idempotent : Bool,
  has_idempotency_key : Bool,
  configured : Int32,
) -> Int32 where {
  proof_require: configured >= 1 && configured <= 16,
  proof_ensure: r => {
    valid_retry_count(r) && ((idempotent || has_idempotency_key) || r == 1)
  },
} {
  if idempotent || has_idempotency_key {
    configured
  } else {
    1
  }
}

///|
/// Streaming decompression preserves non-negative remaining output byte budget.
pub fn decompress_budget_safe(
  produced : Int32,
  delta : Int32,
  limit : Int32,
) -> Int32 where {
  proof_require: produced >= 0 &&
  delta >= 0 &&
  limit >= 0 &&
  produced + delta <= limit,
  proof_ensure: r => non_negative_budget(r) && produced + delta + r == limit,
} {
  limit - (produced + delta)
}

///|
/// RFC 9111: an unsafe HTTP method must invalidate any cached entry for the target URI.
pub fn cache_invalidate_on_unsafe(
  is_safe : Bool,
  entry_present : Bool,
) -> Bool where {
  proof_ensure: r => is_safe || !r,
} {
  if is_safe {
    entry_present
  } else {
    false
  }
}

///|
/// Redirect hopping strictly decreases remaining hops until reaching zero.
pub fn redirect_hops_terminate(
  remaining : Int32,
) -> Int32 where {
  proof_require: remaining > 0 && remaining <= 50,
  proof_ensure: r => r >= 0 && r < remaining,
} {
  remaining - 1
}
