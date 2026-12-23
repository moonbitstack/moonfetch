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
