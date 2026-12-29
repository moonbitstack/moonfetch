// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

// HTTP/3 framing and QUIC control stream setup (RFC 9114).

///|
/// How long a QUIC handshake may take before falling back to TCP.
let quic_timeout : Int32 = 3000

///|
/// The largest field section this side accepts, which is also the QPACK table it asks for.
let field_section : UInt64 = 16384UL

///|
let frame_data : UInt64 = 0UL

///|
let frame_headers : UInt64 = 1UL

///|
let frame_cancel_push : UInt64 = 3UL

///|
let frame_settings : UInt64 = 4UL

///|
let frame_push_promise : UInt64 = 5UL

///|
let frame_goaway : UInt64 = 7UL

///|
let frame_max_push_id : UInt64 = 13UL

///|
/// Part of what arrived on a response stream.
priv enum FramePart {
  Head(Bytes)
  Trailers(Bytes)
  Data(Bytes)
}

///|
/// The frames of a response stream, read as they arrive.
priv struct Frames {
  mut held : Bytes
  mut left : UInt64
  mut head : Bool
  mut trailers : Bool
  limit : UInt64
}

///|
fn Frames::new() -> Frames {
  { held: b"", left: 0UL, head: false, trailers: false, limit: field_section, }
}

///|
fn Frames::idle(self : Frames) -> Bool {
  self.left == 0UL && self.held.length() == 0
}

///|
fn Frames::feed(self : Frames, bytes : Bytes) -> Array[FramePart] raise {
  let out : Array[FramePart] = []
  if bytes.length() > 0 {
    self.held = if self.held.length() == 0 { bytes } else { self.held + bytes }
  }
  for ;; {
    if self.left > 0UL && self.held.length() > 0 {
      let have = self.held.length().to_uint64()
      let take = if have < self.left { have } else { self.left }
      out.push(Data(self.held[0:take.to_int()].to_owned()))
      self.held = self.held[take.to_int():].to_owned()
      self.left = self.left - take
      continue
    }
    if self.held.length() == 0 {
      break
    }
    let (kind, type_len) = match @varint.decode(self.held[:]) {
      Some(v) => v
      None => break
    }
    let (length, len_len) = match @varint.decode(self.held[type_len:]) {
      Some(v) => v
      None => break
    }
    let header = type_len + len_len
    if kind == frame_data {
      guard self.head else {
        raise @http3.Refused::Malformed("DATA before HEADERS (RFC 9114 §4.1)")
      }
      guard !self.trailers else {
        raise @http3.Refused::Malformed(
          "DATA after the trailers (RFC 9114 §4.1)",
        )
      }
      self.held = self.held[header:].to_owned()
      self.left = length
      continue
    }
    guard length <= self.limit else {
      raise @http3.Refused::Malformed(
        "a frame of \{length} octets, over the \{self.limit} this endpoint accepts",
      )
    }
    guard self.held.length() >= header + length.to_int() else { break }
    let payload = self.held[header:header + length.to_int()].to_owned()
    self.held = self.held[header + length.to_int():].to_owned()
    if kind == frame_headers {
      guard !self.trailers else {
        raise @http3.Refused::Malformed(
          "a HEADERS frame after the trailers (RFC 9114 §4.1)",
        )
      }
      if self.head {
        self.trailers = true
        out.push(Trailers(payload))
      } else {
        self.head = true
        out.push(Head(payload))
      }
    } else if kind == frame_cancel_push ||
      kind == frame_settings ||
      kind == frame_push_promise ||
      kind == frame_goaway ||
      kind == frame_max_push_id {
      raise @http3.Refused::Malformed(
        "a control or push frame on a request stream (RFC 9114 §7.2)",
      )
    }
  }
  out
}

///|
fn Frames::end(self : Frames) -> Unit raise {
  guard self.idle() else {
    raise @http3.Refused::Malformed("a response stream ending inside a frame")
  }
}

///|
/// One request in flight on an HTTP/3 connection.
priv struct H3Stream {
  stream : UInt64
  queue : @aqueue.Queue[Piece]
  mut closed : Bool
  mut status : Int32
  headers : Array[(String, String)]
  mut trailers : Array[(String, String)]
  frames : Frames
}

///|
/// An HTTP/3 connection carrying many exchanges at once.
priv struct H3 {
  quic : @udp.Quic
  wake : @cond_var.Cond
  streams : Map[Int32, H3Stream]
  mut next : Int32
  control : UInt64
  mut told : Bytes
  mut stepping : Bool
  mut dead : Bool
  mut going : Bool
}

///|
/// Connect over QUIC, offer `h3`, and state this side's settings on the control stream.
async fn H3::connect(host : String, port : Int32, tls : @tls.Client) -> H3 {
  let quic = @udp.dial(host, port~, tls~)
  match quic.alpn() {
    Some("h3") | None => ()
    Some(name) => {
      quic.close()
      raise Proxy("the server chose \{name}, not h3")
    }
  }
  let control = quic.open_uni()
  let settings = @http3.Settings::new(0UL, field_section, 0UL)
  quic.write(control, @http3.control(settings.pairs()), fin=false)
  {
    quic,
    wake: @cond_var.Cond(),
    streams: Map([]),
    next: 1,
    control,
    told: b"",
    stepping: false,
    dead: false,
    going: false,
  }
}

///|
fn H3::supervise(self : H3) -> Unit raise {
  let arrived = self.quic.take(self.control)
  if arrived.length() > 0 {
    self.told = if self.told.length() == 0 {
      arrived
    } else {
      self.told + arrived
    }
  }
  for ;; {
    let parsed = match @http3.decode(self.told[:], limit=field_section) {
      Some(v) => v
      None => break
    }
    let (frame, used) = parsed
    self.told = self.told[used:].to_owned()
    match frame {
      @http3.Frame::GoAway(_) => self.going = true
      _ => ()
    }
  }
  guard !self.quic.ended(self.control) else {
    raise @http3.Refused::Malformed("the peer ended its control stream")
  }
}

///|
fn H3::give(self : H3, at : Int32, piece : Piece) -> Unit {
  match self.streams.get(at) {
    Some(stream) => ignore(stream.queue.try_put(piece) catch { _ => false })
    None => ()
  }
}

///|
fn H3::section(
  self : H3,
  at : Int32,
  block : Bytes,
  trailers~ : Bool,
) -> Unit raise {
  let fields = @qpack.decode(block) catch {
    @qpack.Refused::Malformed(why) => raise @http3.Refused::Malformed(why)
    @qpack.Refused::Index(..) =>
      raise @http3.Refused::Malformed("a QPACK index this table does not have")
    @qpack.Refused::Exceeded(..) =>
      raise @http3.Refused::Malformed(
        "a QPACK block over the table this side has",
      )
  }
  guard self.streams.get(at) is Some(stream) else { return }
  if trailers {
    stream.trailers = ascii(fields)
    return
  }
  for field in ascii(fields) {
    if field.0 == ":status" {
      stream.status = @string.parse_int(field.1) catch { _ => 0 }
    } else {
      stream.headers.push(field)
    }
  }
  self.give(at, Head(stream.status, stream.headers))
}
