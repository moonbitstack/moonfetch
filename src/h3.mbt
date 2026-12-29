// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

// HTTP/3 request stream exchange and connection stepping (RFC 9114).

///|
fn H3::absorb(self : H3, at : Int32, stream : H3Stream) -> Unit raise {
  let arrived = self.quic.take(stream.stream)
  for part in stream.frames.feed(arrived) {
    match part {
      Head(block) => self.section(at, block, trailers=false)
      Trailers(block) => self.section(at, block, trailers=true)
      Data(bytes) => if bytes.length() > 0 { self.give(at, Body(bytes)) }
    }
  }
  if self.quic.ended(stream.stream) {
    stream.frames.end()
    if !stream.closed {
      stream.closed = true
      self.give(at, End(stream.trailers))
    }
  }
}

///|
fn H3::take(self : H3) -> Unit {
  if !self.dead {
    let outcome = Ok(self.supervise()) catch { e => Err(e) }
    if outcome is Err(_) {
      self.dead = true
    }
  }
  for at, stream in self.streams {
    if stream.closed {
      continue
    }
    let outcome = Ok(self.absorb(at, stream)) catch { e => Err(e) }
    if outcome is Err(_) {
      self.dead = true
      stream.closed = true
      self.give(at, Fail(None))
    }
  }
}

///|
async fn H3::step(self : H3) -> Unit {
  self.stepping = true
  defer {
    self.stepping = false
    self.wake.broadcast()
  }
  let arrived = self.quic.step(timeout=5) catch {
    _ => {
      self.dead = true
      false
    }
  }
  if arrived {
    self.take()
  }
}

///|
async fn H3::wait(self : H3, at : Int32) -> Piece {
  let stream = match self.streams.get(at) {
    Some(stream) => stream
    None => raise Reset(code=refused_stream)
  }
  for ;; {
    let taken = stream.queue.try_get() catch { _ => None }
    match taken {
      Some(piece) => return piece
      None => ()
    }
    if self.dead {
      raise @http2.Incomplete
    }
    if self.stepping {
      self.wake.wait()
    } else {
      self.step()
    }
  }
}

///|
fn H3::open(self : H3, out : Outgoing) -> Int32 raise {
  guard !self.dead && !self.going else { raise Reset(code=refused_stream) }
  let at = self.next
  self.next += 1
  let sid = self.quic.open_bi()
  let fields : Array[@header.Header] = [
    @header.Header::of(":method", out.verb.name()),
    @header.Header::of(":scheme", out.scheme),
    @header.Header::of(":authority", out.authority),
    @header.Header::of(":path", out.target),
  ]
  for f in out.fields {
    let (name, value) = f.ascii()
    let lower = name.to_lower()
    if h2_carries(lower) {
      fields.push(@header.Header::of(lower, value))
    }
  }
  self.streams[at] = {
    stream: sid,
    queue: @aqueue.Queue::Queue(kind=@aqueue.Kind::Unbounded),
    closed: false,
    status: 0,
    headers: [],
    trailers: [],
    frames: Frames::new(),
  }
  let head = @http3.Frame::encode(@http3.Frame::Headers(@qpack.encode(fields)))
  let empty = out.payload.length() is Some(0)
  self.quic.write(sid, head, fin=empty)
  at
}

///|
async fn H3::send_body(self : H3, at : Int32, payload : Payload) -> Unit {
  let stream = match self.streams.get(at) {
    Some(stream) => stream
    None => return
  }
  match payload {
    Whole(bytes) =>
      if bytes.length() > 0 {
        self.quic.write(
          stream.stream,
          @http3.Frame::encode(@http3.Frame::Data(bytes)),
          fin=false,
        )
      }
    Pieces(source) =>
      while source.next() is Some(piece) {
        if piece.length() > 0 {
          self.quic.write(
            stream.stream,
            @http3.Frame::encode(@http3.Frame::Data(piece)),
            fin=false,
          )
        }
      }
  }
}

///|
fn H3::finish(self : H3, at : Int32) -> Unit raise {
  match self.streams.get(at) {
    Some(stream) if !stream.closed =>
      self.quic.write(stream.stream, b"", fin=true)
    _ => ()
  }
}

///|
async fn H3::exchange(self : H3, out : Outgoing, limit : Int32) -> Reply {
  let at = self.open(out)
  self.send_body(at, out.payload)
  self.finish(at)
  let body = Buffer()
  let mut got = 0
  let mut status = 0
  let mut headers = []
  for ;; {
    match self.wait(at) {
      Head(code, fields) => {
        status = code
        headers = fields
      }
      Body(piece) => {
        got += piece.length()
        if got > limit {
          self.abandon(at)
          raise Exceeded(limit~, got~)
        }
        body.write_bytesview(piece)
      }
      End(_) => break
      Fail(code) => failed(code)
    }
  }
  {
    status,
    reason: "",
    version: "HTTP/3",
    headers,
    body: body.to_bytes(),
    reusable: !self.dead && !self.going,
  }
}

///|
fn H3::abandon(self : H3, at : Int32) -> Unit {
  match self.streams.get(at) {
    Some(stream) if !stream.closed => stream.closed = true
    _ => ()
  }
}

///|
fn H3::close(self : H3) -> Unit {
  self.dead = true
  self.quic.close()
}

///|
fn H3::live(self : H3) -> Bool {
  !self.dead && !self.going
}
