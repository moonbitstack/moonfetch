// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// A response as it comes off the wire, and whether its connection may carry another.
priv struct Reply {
  status : Int32
  reason : String
  version : String
  headers : Array[(String, String)]
  body : Bytes
  reusable : Bool
}

///|
/// What one stream has to hand its reader.
priv enum Piece {
  Head(Int32, Array[(String, String)])
  Body(Bytes)
  End(Array[(String, String)])
  /// The stream was reset, or the connection went away under it; `None` means nothing was said.
  Fail(Int32?)
}

///|
/// Header fields as the reader sees them: names lower case, as HTTP/2 writes them.
fn ascii(fields : Array[@header.Header]) -> Array[(String, String)] {
  fields.map(f => {
    let (name, value) = f.ascii()
    (name.to_lower(), value)
  })
}

///|
/// A connection to an origin, in whichever version ALPN settled on.
priv enum Link {
  H1(@tcp.Conn, reused~ : Bool)
  H2(H2, reused~ : Bool)
  H3(H3, reused~ : Bool)
}

///|
/// RFC 7838 `Alt-Svc` entry recorded for an origin.
priv struct AltEntry {
  alts : Array[@hclient.Alternative]
  issued : @moondate.Moment
}

///|
/// Record any `Alt-Svc` header from a response for future opportunistic H3 upgrades.
fn Client::record_altsvc(
  self : Client,
  origin : Origin,
  headers : Array[(String, String)],
) -> Unit {
  guard origin.scheme == "https" else { return }
  let key = origin.key()
  for pair in headers {
    if pair.0.to_lower() == "alt-svc" {
      match @hclient.altsvc(pair.1[:]) {
        None => self.pool.altsvc.remove(key)
        Some(list) if list.length() == 0 => self.pool.altsvc.remove(key)
        Some(list) => {
          let issued = @moondate.Moment::of_epoch(@async.now() / 1000L)
          self.pool.altsvc[key] = { alts: list, issued, }
        }
      }
    }
  }
}

///|
/// Return the freshest advertised HTTP/3 alternative port for `origin`, if any.
fn Client::h3_alt_port(self : Client, origin : Origin) -> Int32? {
  let key = origin.key()
  match self.pool.altsvc.get(key) {
    None => None
    Some(entry) => {
      let now = @moondate.Moment::of_epoch(@async.now() / 1000L)
      match
        @hclient.best(
          entry.alts[:],
          protocols=["h3"],
          issued=entry.issued,
          now~,
        ) {
        Some(alt) if alt.port > 0 => Some(alt.port)
        _ => None
      }
    }
  }
}

///|
/// A fresh connection to the origin, through the proxy and over TLS as the client is set up.
async fn Client::open(self : Client, origin : Origin) -> @tcp.Conn {
  let tls = if origin.scheme == "https" { Some(self.tls) } else { None }
  match self.proxy {
    None => @tcp.dial(origin.host, port=origin.port, tls?)
    Some(proxy) =>
      match proxy.scheme {
        "http" | "https" => {
          let outer = if proxy.scheme == "https" {
            Some({ ..self.tls, alpn: ["http/1.1"], })
          } else {
            None
          }
          let conn = @tcp.dial(proxy.host, port=proxy.port, tls?=outer)
          if origin.scheme == "https" {
            proxy.tunnel(conn, origin.host, origin.port)
            conn.upgrade(self.tls, origin.host)
          } else {
            conn
          }
        }
        _ => {
          let conn = @tcp.dial(proxy.host, port=proxy.port)
          proxy.socks5(conn, origin.host, origin.port)
          if origin.scheme == "https" {
            conn.upgrade(self.tls, origin.host)
          } else {
            conn
          }
        }
      }
  }
}

///|
/// Whether a request to this origin should try QUIC first (explicit `http3` or fresh `Alt-Svc`).
fn Client::wants_h3(self : Client, origin : Origin) -> Bool {
  guard origin.scheme == "https" && !self.pool.tried_h3(origin.key()) else {
    return false
  }
  self.http3 || self.h3_alt_port(origin) is Some(_)
}

///|
/// An HTTP/3 connection to the origin, or `None` when the handshake timed out or was refused.
async fn Client::quic(self : Client, origin : Origin) -> H3? {
  let tls : @tls.Client = { ..self.tls, alpn: ["h3"], }
  let port = self.h3_alt_port(origin).unwrap_or(origin.port)
  let attempt : Result[H3?, Error] = Ok(
    @async.with_timeout_opt(quic_timeout, () => {
      H3::connect(origin.host, port, tls)
    }),
  ) catch {
    _ => Ok(None)
  }
  match attempt {
    Ok(Some(h3)) => Some(h3)
    _ => None
  }
}

///|
/// Whether a fresh connection to this origin should speak HTTP/2.
fn Client::wants_h2(self : Client, origin : Origin, conn : @tcp.Conn) -> Bool {
  if origin.scheme == "http" {
    self.h2c
  } else {
    conn.alpn() is Some("h2")
  }
}

///|
async fn Client::link(self : Client, origin : Origin) -> Link {
  let key = origin.key()
  if self.wants_h3(origin) {
    match self.pool.live_h3(key) {
      Some(h3) => return H3(h3, reused=true)
      None => ()
    }
  }
  match self.pool.live(key) {
    Some(h2) => return H2(h2, reused=true)
    None => ()
  }
  if self.pool.take(key, @async.now()) is Some(conn) {
    return H1(conn, reused=true)
  }
  // A dial is shared: whoever gets here first connects, the rest take what it opened.
  self.pool.dial.acquire()
  defer self.pool.dial.release()
  if self.wants_h3(origin) {
    match self.pool.live_h3(key) {
      Some(h3) => return H3(h3, reused=true)
      None => ()
    }
  }
  match self.pool.live(key) {
    Some(h2) => return H2(h2, reused=true)
    None => ()
  }
  if self.pool.take(key, @async.now()) is Some(conn) {
    return H1(conn, reused=true)
  }
  if self.wants_h3(origin) {
    match self.quic(origin) {
      Some(h3) => {
        self.pool.keep_h3(key, h3)
        return H3(h3, reused=false)
      }
      None => self.pool.refuse_h3(key)
    }
  }
  let conn = self.open(origin)
  if self.wants_h2(origin, conn) {
    let h2 = H2::new(conn)
    self.pool.keep_h2(key, h2)
    return H2(h2, reused=false)
  }
  H1(conn, reused=false)
}

///|
/// Whether a failed exchange may be sent again: only when the connection had carried a request
/// before, its body can be replayed, and the method or the server says nothing was done.
fn retryable(reused : Bool, out : Outgoing, error : Error) -> Bool {
  guard reused else { return false }
  guard out.payload is Whole(_) else { return false }
  out.verb.is_idempotent() || (error is Reset(code~) && code == refused_stream)
}

///|
/// One exchange, on a kept connection when there is one.
async fn Client::exchange(
  self : Client,
  origin : Origin,
  out : Outgoing,
) -> Reply {
  let key = origin.key()
  match self.link(origin) {
    H2(h2, reused~) =>
      h2.exchange(out, self.limits.body) catch {
        e => {
          self.pool.forget(key, h2)
          guard retryable(reused, out, e) else { raise e }
          return self.exchange(origin, out)
        }
      }
    H3(h3, reused~) =>
      h3.exchange(out, self.limits.body) catch {
        e => {
          self.pool.forget_h3(key, h3)
          guard retryable(reused, out, e) else { raise e }
          return self.exchange(origin, out)
        }
      }
    H1(conn, reused~) => {
      let reply = h1(conn, out, self.limits.body) catch {
        e => {
          conn.close()
          guard retryable(reused, out, e) else { raise e }
          return self.exchange(origin, out)
        }
      }
      if reply.reusable {
        self.pool.checkin(key, conn, @async.now())
      } else {
        conn.close()
      }
      reply
    }
  }
}

///|
/// The headers a request goes out with, and the request body as the transport wants it.
async fn Client::pack(
  self : Client,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
  decode~ : Bool,
) -> (Outgoing, Bool) {
  let (all, payload) = prepared(body, fields)
  if self.jar is Some(jar) && !has(all, "cookie") {
    let kept = jar.cookies(url)
    if kept != "" {
      all.push(("cookie", kept))
    }
  }
  let decoding = decode && self.compression && !has(all, "accept-encoding")
  if decoding {
    all.push(("accept-encoding", accept_encodings))
  }
  let out = going(verb, url, all, payload)
  // A cleartext request through an HTTP proxy is sent in absolute form (RFC 9112 §3.2.2).
  let out = match self.proxy {
    Some(proxy) if proxy.absolute() && out.scheme == "http" =>
      { ..out, target: url.encode(), }
    _ => out
  }
  (out, decoding)
}

///|
/// Keep what the response set, record `Alt-Svc`, and decode the body with streaming bomb guard.
async fn Client::settle(
  self : Client,
  url : @moonurl.Url,
  reply : Reply,
  decoding : Bool,
) -> Response {
  self.record_altsvc(Origin::of(url), reply.headers)
  if self.jar is Some(jar) {
    jar.store(url, reply.headers.filter(h => h.0 == "set-cookie").map(h => h.1))
  }
  let (headers, body) = if decoding {
    decoded(reply.headers, reply.body, limit=self.limits.decompress)
  } else {
    (reply.headers, reply.body)
  }
  {
    status: reply.status,
    reason: reply.reason,
    version: reply.version,
    headers,
    url: url.encode(),
    body,
  }
}

///|
/// A fresh connection to the URL's origin, with the client's TLS and proxy rules applied and
/// nothing else on it. The caller owns it; it is not taken from the pool and is not kept.
pub async fn Client::connect(self : Client, url : StringView) -> @tcp.Conn {
  let target = parse(url)
  check(target, url)
  self.open(Origin::of(target))
}
