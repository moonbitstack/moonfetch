// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
let mozilla_roots : Ref[@x509.Roots?] = Ref(None)

///|
/// The Mozilla roots, read once and only when a client is made without its own TLS settings.
fn mozilla() -> @x509.Roots {
  match mozilla_roots.val {
    Some(roots) => roots
    None => {
      let roots = @roots.mozilla()
      mozilla_roots.val = Some(roots)
      roots
    }
  }
}

///|
/// An HTTP client that keeps its connections: idle HTTP/1.1 ones per origin, and one HTTP/2 or
/// HTTP/3 connection per origin for every request to it. Close it when done with it.
struct Client {
  base : @moonurl.Url?
  headers : Array[(String, String)]
  timeout : Int32?
  redirects : Int32
  compression : Bool
  http3 : Bool
  h2c : Bool
  limits : Limits
  tls : @tls.Client
  pool : Pool
  jar : Jar?
  proxy : Proxy?
  transport : &HttpTransport?
}

///|
/// A client.
pub fn Client::new(
  base_url? : String,
  headers? : Array[(String, String)],
  timeout~ : Int32? = Some(timeout),
  redirects~ : Int32 = redirects,
  http2~ : Bool = true,
  compression~ : Bool = true,
  http3~ : Bool = false,
  idle~ : Int32 = idle,
  h2c~ : Bool = false,
  limits~ : Limits = limits,
  jar? : Jar,
  proxy? : Proxy,
  tls? : @tls.Client,
  transport? : &HttpTransport,
  config? : Config,
) -> Client raise Refused {
  let base = match base_url {
    Some(text) => {
      let url = parse(text)
      check(url, text)
      Some(url)
    }
    None => None
  }
  let eff_headers = match (config, headers) {
    (Some(cfg), Some(extra)) => merge(cfg.headers, extra)
    (Some(cfg), None) => cfg.headers
    (None, Some(extra)) => extra
    (None, None) => []
  }
  let eff_timeout = match config {
    Some(cfg) if timeout == Some(config_default_timeout) => cfg.timeout
    _ => timeout
  }
  let eff_redirects = match config {
    Some(cfg) if redirects == config_default_redirects => cfg.redirects
    _ => redirects
  }
  let eff_http2 = match config {
    Some(cfg) => cfg.http2 && http2
    None => http2
  }
  let eff_compression = match config {
    Some(cfg) => cfg.compression && compression
    None => compression
  }
  let eff_http3 = match config {
    Some(cfg) => cfg.http3 || http3
    None => http3
  }
  let eff_h2c = match config {
    Some(cfg) => cfg.h2c || h2c
    None => h2c
  }
  let eff_idle = match config {
    Some(cfg) if idle == config_default_idle => cfg.idle
    _ => idle
  }
  let eff_limits = match config {
    Some(cfg) => cfg.limits
    None => limits
  }
  let eff_idle_timeout = match config {
    Some(cfg) => cfg.idle_timeout
    None => 90000L
  }
  let alpn = if eff_http2 { ["h2", "http/1.1"] } else { ["http/1.1"] }
  let tls = match tls {
    Some(cfg) => { ..cfg, alpn, }
    None => @tls.Client::new(mozilla(), alpn~)
  }
  {
    base,
    headers: eff_headers,
    timeout: eff_timeout,
    redirects: eff_redirects,
    compression: eff_compression,
    http3: eff_http3,
    h2c: eff_h2c,
    limits: eff_limits,
    tls,
    pool: Pool::new(eff_idle, idle_timeout=eff_idle_timeout),
    jar,
    proxy,
    transport,
  }
}

///|
let config_default_timeout : Int32 = 5000

///|
let config_default_redirects : Int32 = 10

///|
let config_default_idle : Int32 = 10

///|
/// Return a new client wrapper sharing the same settings with `middlewares` applied to its
/// transport seam.
pub fn Client::with_middleware(
  self : Client,
  middlewares : ArrayView[Middleware],
) -> Client {
  let base_tr : &HttpTransport = match self.transport {
    Some(tr) => tr
    None => self
  }
  let wrapped = chain(base_tr, middlewares)
  { ..self, transport: Some(wrapped), }
}

///|
/// Run `f` with a freshly created client and always close its pool afterwards.
pub async fn[T] with_client(config? : Config, f : async (Client) -> T) -> T {
  let client = Client::new(config?)
  defer client.close()
  f(client)
}

///|
/// Close every connection the client keeps.
pub fn Client::close(self : Client) -> Unit {
  self.pool.close()
}

///|
async fn Client::send(
  self : Client,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
) -> Response {
  match self.transport {
    Some(tr) => {
      let all = fields.copy()
      if self.jar is Some(jar) && !has(all, "cookie") {
        let kept = jar.cookies(url)
        if kept != "" {
          all.push(("cookie", kept))
        }
      }
      let resp = tr.round_trip(
        Request::new(verb, url.encode(), headers=all, body~),
      )
      if self.jar is Some(jar) {
        jar.store(
          url,
          resp.headers.filter(h => h.0.to_lower() == "set-cookie").map(h => h.1),
        )
      }
      return resp
    }
    None => ()
  }
  let (out, decoding) = self.pack(verb, url, fields, body, decode=true)
  let reply = self.exchange(Origin::of(url), out)
  self.settle(url, reply, decoding)
}

///|
/// Send, then follow what `next_hop` makes of the answer.
async fn Client::follow(
  self : Client,
  hop : Int32,
  limit : Int32,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
) -> Response {
  let response = self.send(verb, url, fields, body)
  match
    next_hop(
      hop,
      limit,
      response.status,
      response.header("location"),
      verb,
      url,
      fields,
      body,
    ) {
    Stop => response
    Again(verb~, url~, fields~, body~) =>
      self.follow(hop + 1, limit, verb, url, fields, body)
  }
}

///|
/// Send a request and read the response whole.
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
  let run = () => {
    self.follow(0, limit, verb, target, fields, body.unwrap_or(Empty))
  }
  match
    (match timeout {
      Some(ms) => Some(ms)
      None => self.timeout
    }) {
    None => run()
    Some(ms) =>
      match @async.with_timeout_opt(ms, run) {
        Some(response) => response
        None => raise Timeout(limit=ms)
      }
  }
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
