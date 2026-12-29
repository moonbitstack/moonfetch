// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// One exchange on the host's `fetch`, with this request's timeout around it.
async fn Client::send(
  self : Client,
  verb : @method.Method,
  url : @moonurl.Url,
  fields : Array[(String, String)],
  body : Body,
  timeout : Int32?,
) -> Response {
  match self.transport {
    Some(tr) =>
      return tr.round_trip(
        Request::new(verb, url.encode(), headers=fields, body~, timeout?),
      )
    None => ()
  }
  // `fetch` writes the length itself, and a page may not set it either.
  let (all, payload) = prepared(body, fields)
  let all = without(all, ["content-length"])
  let target = url.encode()
  let credentials = self.credentials.name()
  let run = () => {
    let answer = ask(target, verb, all, payload, "manual", credentials)
    // A browser hides a cross-origin redirect from the page; the only way to reach what is on
    // the other side is to let the host follow it. Nothing of the chain is visible then.
    let answer = if answer.hidden() {
      ask(target, verb, all, payload, "follow", credentials)
    } else {
      answer
    }
    (answer, unlabelled(answered(answer.headers())))
  }
  let ms = match timeout {
    Some(ms) => Some(ms)
    None => self.timeout
  }
  let (answer, headers) = match ms {
    None => run()
    Some(ms) =>
      match @async.with_timeout_opt(ms, run) {
        Some(reply) => reply
        None => raise Timeout(limit=ms)
      }
  }
  let bytes = read_body(
    @js_async.ReadableStream::from_js(answer.body()),
    self.limits.body,
  )
  {
    status: answer.status(),
    reason: answer.status_text(),
    // The host does not say which version answered: a browser never does, and Node does not
    // expose it either.
    version: "",
    headers,
    url: answer.url(),
    body: bytes,
  }
}

///|
/// Read a whole body, refusing to hold more than `cap` octets.
async fn read_body(stream : @js_async.ReadableStream, cap : Int32) -> Bytes {
  let out = Buffer()
  let mut got = 0
  while stream.read_some(max_len=chunk) is Some(piece) {
    got += piece.length()
    if got > cap {
      stream.close()
      raise Exceeded(limit=cap, got~)
    }
    out.write_bytesview(piece)
  }
  out.to_bytes()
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
  timeout : Int32?,
) -> Response {
  let response = self.send(verb, url, fields, body, timeout)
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
      self.follow(hop + 1, limit, verb, url, fields, body, timeout)
  }
}
