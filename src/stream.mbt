// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Send a request and return once its head is in; the body is read with `Stream::next`.
pub async fn Client::stream(
  self : Client,
  verb : @method.Method,
  url : StringView,
  query? : Array[(String, String)],
  headers? : Array[(String, String)],
  body? : Body,
  timeout? : Int32,
  redirects? : Int32,
) -> Stream {
  let mut target = located(self.base, url, query)
  let mut fields = merge(self.headers, headers.unwrap_or([]))
  let mut payload = body.unwrap_or(Empty)
  let mut verb = verb
  let limit = redirects.unwrap_or(self.redirects)
  let mut hop = 0
  for ;; {
    let stream = self.open_stream(verb, target, fields, payload, timeout)
    guard limit > 0 &&
      stream.status() is (301 | 302 | 303 | 307 | 308) &&
      stream.header("location") is Some(location) else {
      return stream
    }
    if hop == limit {
      stream.close()
      raise Redirects(limit~)
    }
    ignore(stream.bytes(limit=self.limits.body))
    let next = target.resolve(parse(location))
    check(next, location)
    let to_get = (stream.status() == 303 && !(verb is Head)) ||
      (stream.status() is (301 | 302) && verb is Post)
    if to_get {
      verb = Get
      payload = Empty
      fields = without(fields, ["content-type", "content-length"])
    }
    if Origin::of(next).key() != Origin::of(target).key() {
      fields = without(fields, ["authorization", "cookie"])
    }
    target = next
    hop += 1
  }
  abort("unreachable")
}

///|
async fn Client::open_stream(
  self : Client,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
  timeout : Int32?,
) -> Stream {
  let ms = match timeout {
    Some(ms) => Some(ms)
    None => self.timeout
  }
  let run = () => self.begin(verb, url, fields, body, ms)
  match ms {
    None => run()
    Some(ms) =>
      match @async.with_timeout_opt(ms, run) {
        Some(stream) => stream
        None => raise Timeout(limit=ms)
      }
  }
}

///|
async fn Client::begin(
  self : Client,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
  timeout : Int32?,
) -> Stream {
  let (out, decoding) = self.pack(verb, url, fields, body, decode=false)
  let origin = Origin::of(url)
  let key = origin.key()
  let head = match self.link(origin) {
    H3(h3, reused=_) => {
      errdefer self.pool.forget_h3(key, h3)
      let at = h3.open(out)
      h3.send_body(at, out.payload)
      h3.finish(at)
      let mut status = 0
      let mut answer = []
      for ;; {
        match h3.wait(at) {
          Head(code, headers) => {
            status = code
            answer = headers
            break
          }
          Body(_) => ()
          End(_) => raise @http2.Incomplete
          Fail(code) => failed(code)
        }
      }
      (status, "", "HTTP/3", answer, StreamBody::Hay3(h3, at))
    }
    H2(h2, reused=_) => {
      errdefer self.pool.forget(key, h2)
      let id = h2.open(out)
      h2.send_body(id, out.payload)
      h2.finish(id)
      let mut status = 0
      let mut answer = []
      for ;; {
        match h2.wait(id) {
          Head(code, headers) => {
            status = code
            answer = headers
            break
          }
          Body(_) => ()
          End(_) => raise @http2.Incomplete
          Fail(code) => failed(code)
        }
      }
      (status, "", "HTTP/2", answer, StreamBody::Hay2(h2, id))
    }
    H1(conn, reused=_) => {
      errdefer conn.close()
      let (head, reader) = h1_open(conn, out)
      (
        head.status,
        head.reason,
        head.version,
        head.headers,
        StreamBody::Hay1(conn, reader, key, self.pool),
      )
    }
  }
  let (status, reason, version, headers, source) = head
  self.record_altsvc(origin, headers)
  if self.jar is Some(jar) {
    jar.store(url, headers.filter(h => h.0 == "set-cookie").map(h => h.1))
  }
  let decoder_ = if decoding {
    Decoder::for_headers(headers, self.limits.decompress)
  } else {
    None
  }
  {
    status_: status,
    reason_: reason,
    version_: version,
    headers_: headers,
    url_: url.encode(),
    timeout_: timeout,
    limit_: self.limits.body,
    decoder_,
    body_: source,
  }
}
