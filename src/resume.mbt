// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Result of a resumable `Range` + `If-Range` download.
#derive(Eq, Debug)
pub(all) struct Download {
  /// Full assembled body (existing prefix + newly fetched bytes, or fresh body on `200`).
  body : Bytes
  /// Whether the download resumed from the existing prefix (`206`) or restarted (`200`).
  resumed : Bool
  /// Updated `ETag` returned by the server, if present.
  etag : String?
  /// Total bytes downloaded during this call.
  fetched : Int64
}

///|
pub extend Download with Eq::{equal, not_equal}

///|
pub extend Download with Debug::{to_repr}

///|
/// Perform a resumable download over any [`HttpTransport`] using `Range` and `If-Range`.
///
/// When `existing` is non-empty, sends `Range: bytes=N-` (and `If-Range: <etag>` if supplied).
/// On `206 Partial Content`, appends the new bytes to `existing`. On `200 OK` (for example when
/// the server's `ETag` changed), discards `existing` and returns the fresh body instead.
pub async fn download_resumable(
  transport : &HttpTransport,
  url : String,
  existing~ : Bytes = b"",
  etag? : String,
  headers~ : Array[(String, String)] = [],
  on_progress? : (Int64, Int64?) -> Unit,
) -> Download {
  let mut req = Request::new(@method.Method::Get, url, headers=headers.copy())
  let offset = existing.length().to_int64()
  if offset > 0L {
    req = req.with_header("range", "bytes=\{offset}-")
    match etag {
      Some(tag) if tag != "" => req = req.with_header("if-range", tag)
      _ => ()
    }
  }
  let resp = transport.round_trip(req)
  let new_etag = resp.header("etag")
  let total : Int64? = match resp.header("content-length") {
    Some(s) =>
      Some(@string.parse_int(s.trim(chars=" \t")).to_int64()) catch {
        _ => None
      }
    None => None
  }
  let fetched = resp.body.length().to_int64()
  if resp.status == 206 && offset > 0L {
    let merged = existing + resp.body
    match on_progress {
      Some(cb) => cb(merged.length().to_int64(), total.map(t => t + offset))
      None => ()
    }
    return { body: merged, resumed: true, etag: new_etag, fetched, }
  }
  if resp.status == 200 || resp.status == 206 {
    match on_progress {
      Some(cb) => cb(fetched, total)
      None => ()
    }
    return { body: resp.body, resumed: false, etag: new_etag, fetched, }
  }
  raise Status(status=resp.status, url=resp.url)
}

///|
/// Convenience wrapper calling [`download_resumable`] through this [`Client`].
pub async fn Client::download_resumable(
  self : Client,
  url : String,
  existing~ : Bytes = b"",
  etag? : String,
  headers~ : Array[(String, String)] = [],
  on_progress? : (Int64, Int64?) -> Unit,
) -> Download {
  download_resumable(self, url, existing~, etag?, headers~, on_progress?)
}
