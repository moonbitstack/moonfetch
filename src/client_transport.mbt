// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
pub impl HttpTransport for Client with fn round_trip(self, req) {
  self.request(
    req.method_,
    req.url[:],
    query=req.query,
    headers=req.headers,
    body=req.body,
    timeout?=req.timeout,
    redirects?=req.redirects,
  )
}
