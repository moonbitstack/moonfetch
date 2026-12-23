///|
test "moonfetch formal laws" {
  assert_eq(@laws.clamp_max_redirects(-1), 0)
  assert_eq(@laws.clamp_max_redirects(100), 50)
  assert_eq(@laws.clamp_max_redirects(10), 10)
  assert_eq(@laws.remaining_body_limit(512, 4096), 3584)
  assert_true(@laws.valid_timeout_ms(5000))
}
