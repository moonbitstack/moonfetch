// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

// The client a browser or Node has: `fetch` there, no socket of this library's own, and the
// same shapes and rules as the client the other host has.

///|
/// What the host does with the cookies it keeps for the page or the process. A browser decides
/// that itself; `fetch` is told which of the three it may use (WHATWG Fetch §3.4).
#derive(Eq, Debug)
pub(all) enum Credentials {
  /// Send none, and store none.
  Omit
  /// Send and store the ones of this origin.
  SameOrigin
  /// Send and store the ones of any origin the page may reach.
  Include
}

///|
pub extend Credentials with Eq::{equal, not_equal}

///|
pub extend Credentials with Debug::{to_repr}

///|
fn Credentials::name(self : Credentials) -> String {
  match self {
    Omit => "omit"
    SameOrigin => "same-origin"
    Include => "include"
  }
}

///|
/// An HTTP client over the host's `fetch`.
///
/// `base_url` is the prefix relative URLs are joined to, as the client the other host has joins
/// them. `headers` go on every request. `timeout` bounds each request, redirects included;
/// `None` waits for ever. `redirects` caps how many are followed; 0 follows none. `credentials`
/// is what the host may do with its cookies. `limits` bounds a buffered response.
///
/// The host owns the connections, the cookie store, the proxy settings and the content codings,
/// so there is no pool, jar or proxy here: `close` has nothing to close.
pub struct Client {
  base : @moonurl.Url?
  headers : Array[(String, String)]
  timeout : Int32?
  redirects : Int32
  credentials : Credentials
  limits : Limits
  transport : &HttpTransport?
}

///|
/// A client.
pub fn Client::new(
  base_url? : String,
  headers? : Array[(String, String)],
  timeout~ : Int32? = Some(timeout),
  redirects~ : Int32 = redirects,
  credentials~ : Credentials = SameOrigin,
  limits~ : Limits = limits,
  transport? : &HttpTransport,
) -> Client raise Refused {
  let base = match base_url {
    Some(text) => {
      let url = parse(text)
      check(url, text)
      Some(url)
    }
    None => None
  }
  {
    base,
    headers: headers.unwrap_or([]),
    timeout,
    redirects,
    credentials,
    limits,
    transport,
  }
}

///|
/// Nothing to do: the connections are the host's. Kept so that one program reads the same on
/// either host.
pub fn Client::close(_self : Client) -> Unit {
  ()
}

///|
/// Send a request and read the response whole.
///
/// `query` is added to the URL's own query; `headers` replace the client's of the same name;
/// `timeout` and `redirects` replace the client's for this request.
pub async fn Client::request(
  self : Client,
  verb : @method.Method,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  body? : Body,
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  let target = located(self.base, url, query)
  let fields = merge(self.headers, headers.unwrap_or([]))
  let limit = redirects.unwrap_or(self.redirects)
  self.follow(0, limit, verb, target, fields, body.unwrap_or(Empty), timeout)
}

///|
pub async fn Client::get(
  self : Client,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Get, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::head(
  self : Client,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Head, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::delete(
  self : Client,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Delete, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::options(
  self : Client,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Options, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::post(
  self : Client,
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Post, url, body?, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::put(
  self : Client,
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Put, url, body?, query?, headers?, timeout?, redirects?)
}

///|
pub async fn Client::patch(
  self : Client,
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  self.request(Patch, url, body?, query?, headers?, timeout?, redirects?)
}

///|
/// One request on a client of its own. A host that keeps connections keeps them for this one
/// request too, and decides for how long.
pub async fn request(
  verb : @method.Method,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  body? : Body,
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  let client = Client::new()
  client.request(verb, url, query?, headers?, body?, timeout?, redirects?)
}

///|
pub async fn get(
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Get, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn head(
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Head, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn delete(
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Delete, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn options(
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Options, url, query?, headers?, timeout?, redirects?)
}

///|
pub async fn post(
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Post, url, body?, query?, headers?, timeout?, redirects?)
}

///|
pub async fn put(
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Put, url, body?, query?, headers?, timeout?, redirects?)
}

///|
pub async fn patch(
  url : StringView,
  body? : Body,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  timeout? : Int32,
  redirects? : Int32,
) -> Response {
  request(Patch, url, body?, query?, headers?, timeout?, redirects?)
}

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

///|
pub impl StreamTransport for Client with fn round_trip_stream(self, req) {
  self.stream(
    req.method_,
    req.url[:],
    query=req.query,
    headers=req.headers,
    body=req.body,
    timeout?=req.timeout,
    redirects?=req.redirects,
  )
}
