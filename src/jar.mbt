// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// A cookie store for a `Client` (RFC 6265bis).
///
/// One jar may be shared by several clients and by tasks: every change goes through a lock.
/// Uses `@moonurl/psl` for public suffix isolation and supports CHIPS `Partitioned` cookies
/// plus deterministic JSON snapshot persistence (`to_json` / `from_json`).
struct Jar {
  lock : @async.Mutex
  store : Ref[Array[Stored]]
}

///|
/// An empty jar.
pub fn Jar::new() -> Jar {
  { lock: @async.Mutex(), store: Ref([]), }
}

///|
pub fn Jar::clear(self : Jar) -> Unit {
  self.store.val = []
}

///|
/// How many cookies the jar holds.
pub fn Jar::size(self : Jar) -> Int32 {
  self.store.val.length()
}

///|
/// Take the cookies out of a response (RFC 6265bis §5.3).
///
/// Pass `top_site` to isolate `Partitioned` (CHIPS) cookies by top-level site.
pub async fn Jar::store(
  self : Jar,
  url : @moonurl.Url,
  values : Array[String],
  top_site? : String,
) -> Unit {
  guard values.length() > 0 else { return }
  let now = @async.now()
  let request_path = match url.path {
    "" => "/"
    path => path
  }
  self.lock.acquire()
  defer self.lock.release()
  let kept = self.store.val.copy()
  for value in values {
    let parsed = @cookie.Cookie::decode(value) catch { _ => continue }
    guard parsed.name != "" else { continue }
    let (domain, host_only) = match cookie_domain(url, parsed.domain) {
      Some(pair) => pair
      None => continue
    }
    guard !parsed.name.has_prefix("__Host-") ||
      (parsed.secure && host_only && parsed.path == Some("/")) else {
      continue
    }
    guard !parsed.name.has_prefix("__Secure-") || parsed.secure else {
      continue
    }
    let partition = if has_partitioned(value) {
      // CHIPS requires Partitioned cookies to be Secure.
      guard parsed.secure else { continue }
      match top_site {
        Some(site) => Some(site.to_lower())
        None => Some(url.host.unwrap_or(domain).to_lower())
      }
    } else {
      None
    }
    let path = parsed.path.unwrap_or(default_path(request_path))
    let at = entry_at(kept, parsed.name, domain, path, partition)
    let dead = match parsed.max_age {
      Some(age) =>
        if age <= 0 {
          Some(None)
        } else {
          Some(Some(now + age.to_int64() * 1000))
        }
      None =>
        match parsed.expires {
          Some(moment) =>
            match moment.epoch() {
              Some(epoch) => Some(Some(epoch * 1000))
              None => None
            }
          None => None
        }
    }
    match dead {
      Some(None) => {
        match at {
          Some(i) => ignore(kept.remove(i))
          None => ()
        }
        continue
      }
      _ => ()
    }
    let expires = match dead {
      Some(Some(ts)) => Some(ts)
      _ => None
    }
    let fresh : Stored = {
      name: parsed.name,
      value: parsed.value,
      domain,
      host_only,
      path,
      expires,
      created: match at {
        Some(i) => kept[i].created
        None => now
      },
      secure: parsed.secure,
      partition,
    }
    match at {
      Some(i) => kept[i] = fresh
      None => kept.push(fresh)
    }
  }
  let live = kept.filter(c => {
    match c.expires {
      Some(at) => at > now
      None => true
    }
  })
  let trimmed : Array[Stored] = []
  for cookie in live {
    let mut same = 0
    for other in trimmed {
      if other.domain == cookie.domain {
        same += 1
      }
    }
    if same >= per_domain {
      continue
    }
    trimmed.push(cookie)
  }
  while trimmed.length() > per_jar {
    let mut oldest = 0
    for i in 1..<trimmed.length() {
      if trimmed[i].created < trimmed[oldest].created {
        oldest = i
      }
    }
    ignore(trimmed.remove(oldest))
  }
  self.store.val = trimmed
}

///|
/// The `Cookie` header for a request to `url` (RFC 6265bis §5.4).
pub async fn Jar::cookies(
  self : Jar,
  url : @moonurl.Url,
  top_site? : String,
) -> String {
  let host = url.host.unwrap_or("").to_lower()
  let path = match url.path {
    "" => "/"
    path => path
  }
  let secure = url.scheme is Some("https")
  let req_partition = top_site.map(s => s.to_lower())
  let now = @async.now()
  self.lock.acquire()
  let held = self.store.val
  self.lock.release()
  let out = []
  for cookie in held {
    guard cookie.expires is None || cookie.expires.unwrap() > now else {
      continue
    }
    let part_ok = match cookie.partition {
      None => true
      Some(p) =>
        req_partition == Some(p) || (req_partition is None && p == host)
    }
    guard part_ok else { continue }
    let fits = if cookie.host_only {
      host == cookie.domain
    } else {
      domain_match(host, cookie.domain)
    }
    if fits && path_match(path, cookie.path) && (!cookie.secure || secure) {
      out.push(cookie)
    }
  }
  out.sort_by((a, b) => {
    if a.path.length() != b.path.length() {
      b.path.length() - a.path.length()
    } else if a.created < b.created {
      -1
    } else if a.created > b.created {
      1
    } else {
      0
    }
  })
  let header = StringBuilder()
  let mut first = true
  for cookie in out {
    if !first {
      header.write_string("; ")
    }
    first = false
    header.write_string("\{cookie.name}=\{cookie.value}")
  }
  header.to_string()
}

///|
/// Serialize all stored cookies to a deterministic JSON string.
pub fn Jar::to_json(self : Jar) -> String {
  let items : Array[Json] = self.store.val.map(c => {
    let expires : Json = match c.expires {
      Some(ms) => Json::number(ms.to_double())
      None => Json::null()
    }
    let partition : Json = match c.partition {
      Some(p) => Json::string(p)
      None => Json::null()
    }
    Json::object({
      "name": Json::string(c.name),
      "value": Json::string(c.value),
      "domain": Json::string(c.domain),
      "host_only": Json::boolean(c.host_only),
      "path": Json::string(c.path),
      "expires": expires,
      "created": Json::number(c.created.to_double()),
      "secure": Json::boolean(c.secure),
      "partition": partition,
    })
  })
  @moonjson.dumps(Json::array(items))
}

///|
/// Restore a `Jar` from a JSON snapshot created by `Jar::to_json`.
pub fn Jar::from_json(text : StringView) -> Jar raise @moonjson.Refused {
  let root = @moonjson.loads(text, flavor=@moonjson.strict)
  let out : Array[Stored] = []
  match root {
    Array(items) =>
      for item in items {
        match item {
          Object(map) => {
            let str_of = (k : String, fallback : String) => {
              match map.get(k) {
                Some(String(s)) => s
                _ => fallback
              }
            }
            let bool_of = (k : String, fallback : Bool) => {
              match map.get(k) {
                Some(True) => true
                Some(False) => false
                _ => fallback
              }
            }
            let expires : Int64? = match map.get("expires") {
              Some(Number(n, ..)) => Some(n.to_int64())
              _ => None
            }
            let created : Int64 = match map.get("created") {
              Some(Number(n, ..)) => n.to_int64()
              _ => 0L
            }
            let partition : String? = match map.get("partition") {
              Some(String(s)) => Some(s)
              _ => None
            }
            out.push({
              name: str_of("name", ""),
              value: str_of("value", ""),
              domain: str_of("domain", ""),
              host_only: bool_of("host_only", true),
              path: str_of("path", "/"),
              expires,
              created,
              secure: bool_of("secure", false),
              partition,
            })
          }
          _ => ()
        }
      }
    _ => ()
  }
  { lock: @async.Mutex(), store: Ref(out), }
}
