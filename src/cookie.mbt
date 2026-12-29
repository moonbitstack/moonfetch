// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// A cookie as it is kept: the RFC 6265bis state, not the wire form.
priv struct Stored {
  name : String
  value : String
  domain : String
  host_only : Bool
  path : String
  /// When it dies, in milliseconds since the epoch; `None` is a session cookie.
  expires : Int64?
  created : Int64
  secure : Bool
  /// CHIPS top-level site partition key when `Partitioned` attribute is set.
  partition : String?
}

///|
/// How many cookies one domain may hold, and how many one jar keeps (RFC 6265bis §6.1).
let per_domain : Int32 = 50

///|
let per_jar : Int32 = 3000

///|
fn ip_literal(host : String) -> Bool {
  if host.contains(":") {
    return true
  }
  let parts = host.split(".").to_array()
  if parts.length() != 4 {
    return false
  }
  for part in parts {
    guard part.length() > 0 && part.length() <= 3 else { return false }
    for c in part {
      guard c is ('0'..<='9') else { return false }
    }
  }
  true
}

///|
fn domain_match(host : String, domain : String) -> Bool {
  if host == domain {
    return true
  }
  guard !ip_literal(host) else { return false }
  host.has_suffix(".\{domain}")
}

///|
fn last_slash(path : StringView) -> Int32 {
  let mut at = -1
  for i in 0..<path.length() {
    if path[i] == '/' {
      at = i
    }
  }
  at
}

///|
fn default_path(path : StringView) -> String {
  guard path.has_prefix("/") else { return "/" }
  let at = last_slash(path)
  if at <= 0 {
    return "/"
  }
  path[0:at].to_owned()
}

///|
fn path_match(request : StringView, path : StringView) -> Bool {
  if request == path {
    return true
  }
  guard request.has_prefix(path) else { return false }
  guard path.has_suffix("/") else {
    return request.length() > path.length() && request[path.length()] == '/'
  }
  true
}

///|
fn cookie_domain(url : @moonurl.Url, named : String?) -> (String, Bool)? {
  let host = url.host.unwrap_or("").to_lower()
  guard host != "" else { return None }
  match named {
    None => Some((host, true))
    Some(text) => {
      let lower = text.to_lower()
      let domain = lower.strip_prefix(".").unwrap_or(lower).to_owned()
      guard domain != "" && !ip_literal(host) else { return None }
      guard domain_match(host, domain) else { return None }
      guard !@psl.is_public_suffix(domain[:]) else { return None }
      Some((domain, false))
    }
  }
}

///|
fn has_partitioned(raw : String) -> Bool {
  for part in raw.split(";") {
    if part.trim(chars=" \t").to_owned().to_lower() == "partitioned" {
      return true
    }
  }
  false
}

///|
fn entry_at(
  kept : Array[Stored],
  name : String,
  domain : String,
  path : String,
  partition : String?,
) -> Int32? {
  for i, cookie in kept {
    if cookie.name == name &&
      cookie.domain == domain &&
      cookie.path == path &&
      cookie.partition == partition {
      return Some(i)
    }
  }
  None
}
