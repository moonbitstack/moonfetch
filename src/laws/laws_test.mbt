///|
test "moonfetch formal laws" {
  assert_eq(@laws.clamp_max_redirects(-1), 0)
  assert_eq(@laws.clamp_max_redirects(100), 50)
  assert_eq(@laws.clamp_max_redirects(10), 10)
  assert_eq(@laws.remaining_body_limit(512, 4096), 3584)
  assert_true(@laws.valid_timeout_ms(5000))
  assert_false(@laws.strip_sensitive_cross_origin(false, true, true))
  assert_true(@laws.strip_sensitive_cross_origin(true, true, false))
  assert_eq(@laws.retry_attempts_bound(false, false, 5), 1)
  assert_eq(@laws.retry_attempts_bound(false, true, 5), 5)
  assert_eq(@laws.retry_attempts_bound(true, false, 5), 5)
  assert_eq(@laws.decompress_budget_safe(100, 200, 1000), 700)
  assert_false(@laws.cache_invalidate_on_unsafe(false, true))
  assert_true(@laws.cache_invalidate_on_unsafe(true, true))
  assert_eq(@laws.redirect_hops_terminate(10), 9)
}
