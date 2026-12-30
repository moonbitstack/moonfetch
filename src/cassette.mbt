// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Recording/replaying mode for [`CassetteTransport`].
#derive(Eq, Debug)
pub(all) enum CassetteMode {
  Record
  ReplayOnly
  Auto
}

///|
pub extend CassetteMode with Eq::{equal, not_equal}

///|
pub extend CassetteMode with Debug::{to_repr}

///|
/// One redacted HTTP interaction stored inside a VCR cassette.
#derive(Eq, Debug)
pub(all) struct Entry {
  method_ : String
  url : String
  req_headers : Array[(String, String)]
  status : Int32
  reason : String
  version : String
  resp_headers : Array[(String, String)]
  body : String
}

///|
pub extend Entry with Eq::{equal, not_equal}

///|
pub extend Entry with Debug::{to_repr}

///|
let redacted_placeholder : String = "[REDACTED]"

///|
fn is_sensitive_header(name : String) -> Bool {
  match name.to_lower() {
    "authorization"
    | "proxy-authorization"
    | "cookie"
    | "set-cookie"
    | "x-api-key"
    | "api-key" => true
    _ => false
  }
}

///|
fn redact_headers(headers : Array[(String, String)]) -> Array[(String, String)] {
  headers.map(pair => {
    if is_sensitive_header(pair.0) {
      (pair.0.to_lower(), redacted_placeholder)
    } else {
      (pair.0.to_lower(), pair.1)
    }
  })
}

///|
/// VCR cassette transport for deterministic offline replay with automatic credential redaction.
struct CassetteTransport {
  inner : &HttpTransport
  mode : CassetteMode
  entries : Array[Entry]
  mut cursor : Int32
}

///|
/// Wrap `inner` with a [`CassetteTransport`].
pub fn CassetteTransport::new(
  inner : &HttpTransport,
  mode~ : CassetteMode = Auto,
  entries~ : Array[Entry] = [],
) -> CassetteTransport {
  { inner, mode, entries: entries.copy(), cursor: 0, }
}

///|
/// Return all recorded or loaded cassette entries.
pub fn CassetteTransport::entries(self : CassetteTransport) -> Array[Entry] {
  self.entries.copy()
}

///|
/// Serialize the cassette to a deterministic JSON string.
pub fn CassetteTransport::to_json(self : CassetteTransport) -> String {
  let items : Array[Json] = self.entries.map(e => {
    let req_h : Array[Json] = e.req_headers.map(p => {
      [Json::string(p.0), Json::string(p.1)]
    })
    let resp_h : Array[Json] = e.resp_headers.map(p => {
      [Json::string(p.0), Json::string(p.1)]
    })
    Json::object({
      "method": Json::string(e.method_),
      "url": Json::string(e.url),
      "req_headers": Json::array(req_h),
      "status": Json::number(e.status.to_double()),
      "reason": Json::string(e.reason),
      "version": Json::string(e.version),
      "resp_headers": Json::array(resp_h),
      "body": Json::string(e.body),
    })
  })
  @moonjson.dumps(Json::array(items))
}

///|
fn decode_pairs(value : Json?) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  match value {
    Some(Array(list)) =>
      for item in list {
        match item {
          Array([String(k), String(v)]) => out.push((k, v))
          _ => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// Load cassette entries from a JSON string produced by `to_json`.
pub fn CassetteTransport::from_json(
  inner : &HttpTransport,
  text : StringView,
  mode~ : CassetteMode = ReplayOnly,
) -> CassetteTransport raise @moonjson.Refused {
  let root = @moonjson.loads(text, flavor=@moonjson.strict)
  let entries : Array[Entry] = []
  match root {
    Array(items) =>
      for item in items {
        match item {
          Object(map) => {
            let method_ = match map.get("method") {
              Some(String(s)) => s
              _ => "GET"
            }
            let url = match map.get("url") {
              Some(String(s)) => s
              _ => ""
            }
            let status = match map.get("status") {
              Some(Number(n, ..)) => n.to_int()
              _ => 200
            }
            let reason = match map.get("reason") {
              Some(String(s)) => s
              _ => ""
            }
            let version = match map.get("version") {
              Some(String(s)) => s
              _ => "HTTP/1.1"
            }
            let body = match map.get("body") {
              Some(String(s)) => s
              _ => ""
            }
            entries.push({
              method_,
              url,
              req_headers: decode_pairs(map.get("req_headers")),
              status,
              reason,
              version,
              resp_headers: decode_pairs(map.get("resp_headers")),
              body,
            })
          }
          _ => ()
        }
      }
    _ => ()
  }
  CassetteTransport::new(inner, mode~, entries~)
}

///|
fn CassetteTransport::replay(
  self : CassetteTransport,
  req : Request,
) -> Response? {
  let want_method = req.method_.name()
  for i = self.cursor; i < self.entries.length(); i = i + 1 {
    let e = self.entries[i]
    if e.method_ == want_method && e.url == req.url {
      self.cursor = i + 1
      return Some({
        status: e.status,
        reason: e.reason,
        version: e.version,
        headers: e.resp_headers.copy(),
        url: e.url,
        body: @utf8.encode(e.body),
      })
    }
  }
  None
}

///|
pub impl HttpTransport for CassetteTransport with fn round_trip(self, req) {
  match self.mode {
    ReplayOnly =>
      match self.replay(req) {
        Some(resp) => resp
        None =>
          raise Status(
            status=599,
            url="cassette miss: \{req.method_.name()} \{req.url}",
          )
      }
    Auto =>
      match self.replay(req) {
        Some(resp) => resp
        None => self.record_one(req)
      }
    Record => self.record_one(req)
  }
}

///|
async fn CassetteTransport::record_one(
  self : CassetteTransport,
  req : Request,
) -> Response {
  let resp = self.inner.round_trip(req)
  self.entries.push({
    method_: req.method_.name(),
    url: req.url,
    req_headers: redact_headers(req.headers),
    status: resp.status,
    reason: resp.reason,
    version: resp.version,
    resp_headers: redact_headers(resp.headers),
    body: resp.text(),
  })
  resp
}
