// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
fn frame_of(
  fin : Bool,
  opcode : @frame.Opcode,
  payload : Bytes,
) -> @frame.Frame {
  { fin, opcode, payload, }
}

///|
async fn WebSocket::fill(self : WebSocket) -> Bool {
  match self.conn.read_some(max_len=16384) {
    Some(data) => {
      self.held.write_bytesview(data)
      true
    }
    None => false
  }
}

///|
async fn WebSocket::frame(self : WebSocket) -> @frame.Frame? {
  for ;; {
    let bytes = self.held.to_bytes()
    match @frame.decode(bytes[:], client=false, limit~) {
      Some((frame, used)) => {
        let rest = Buffer()
        rest.write_bytesview(bytes[used:])
        self.held = rest
        return Some(frame)
      }
      None => if !self.fill() { return None }
    }
  }
}

///|
async fn WebSocket::write(self : WebSocket, frame : @frame.Frame) -> Unit {
  let mask = @moonseed.bytes(4, @system.source)
  self.conn.write(frame.encode(mask~))
}

///|
/// Send an RFC 6455 `Ping` frame to keep the connection alive.
pub async fn WebSocket::ping(self : WebSocket, payload~ : Bytes = b"") -> Unit {
  guard !self.closed else { raise Protocol("the connection is closed") }
  self.write(frame_of(true, @frame.Ping, payload))
}

///|
/// Send a message, compressing data frames via `permessage-deflate` when negotiated.
pub async fn WebSocket::send(self : WebSocket, message : Message) -> Unit {
  guard !self.closed else { raise Protocol("the connection is closed") }
  match message {
    Text(text) => {
      let bytes = @utf8.encode(text)
      match self.pmd_writer {
        Some(w) => {
          let (f, _) = w.frame(@frame.Text, bytes[:], fin=true)
          self.write(f)
        }
        None => self.write(frame_of(true, @frame.Text, bytes))
      }
    }
    Binary(bytes) =>
      match self.pmd_writer {
        Some(w) => {
          let (f, _) = w.frame(@frame.Binary, bytes[:], fin=true)
          self.write(f)
        }
        None => self.write(frame_of(true, @frame.Binary, bytes))
      }
    Close(status~, reason~) => {
      self.write(
        frame_of(
          true,
          @frame.Close,
          @frame.close(status, reason=@utf8.decode_lossy(reason[:])),
        ),
      )
      self.closed = true
      self.conn.close()
    }
  }
}

///|
pub async fn WebSocket::send_text(self : WebSocket, text : StringView) -> Unit {
  self.send(Text(text.to_owned()))
}

///|
pub async fn WebSocket::send_binary(self : WebSocket, bytes : Bytes) -> Unit {
  self.send(Binary(bytes))
}

///|
fn assemble(opcode : @frame.Opcode, payload : Bytes) -> Message raise {
  match opcode {
    Text => Text(@utf8.decode_lossy(payload[:]))
    Binary => Binary(payload)
    _ => raise Protocol("a data message must be text or binary")
  }
}

///|
/// Read the next message, answering `Ping` frames and sending periodic heartbeat pings if
/// configured. Returns `None` once closed.
pub async fn WebSocket::recv(self : WebSocket) -> Message? {
  guard !self.closed else { return None }
  match self.heartbeat_ms {
    None => self.recv_loop()
    Some(ms) =>
      match @async.with_timeout_opt(ms, () => self.recv_loop()) {
        Some(msg) => msg
        None => {
          self.ping()
          self.recv_loop()
        }
      }
  }
}

///|
async fn WebSocket::recv_loop(self : WebSocket) -> Message? {
  let mut kind : @frame.Opcode? = None
  let body = Buffer()
  for ;; {
    let frame = match self.frame() {
      Some(frame) => frame
      None => {
        self.closed = true
        return None
      }
    }
    match frame.opcode {
      @frame.Ping => self.write(frame_of(true, @frame.Pong, frame.payload))
      @frame.Pong => ()
      @frame.Close => {
        let status = @frame.status(frame.payload[:])
        let reason = @frame.reason(frame.payload[:])
        if !self.closed {
          self.write(frame_of(true, @frame.Close, frame.payload))
        }
        self.closed = true
        self.conn.close()
        return Some(Close(status~, reason~))
      }
      @frame.Text | @frame.Binary => {
        guard kind is None else {
          raise Protocol("a new message began before the last one ended")
        }
        if frame.fin {
          return Some(assemble(frame.opcode, frame.payload))
        }
        kind = Some(frame.opcode)
        body.write_bytesview(frame.payload)
      }
      @frame.Continuation => {
        let opcode = match kind {
          Some(opcode) => opcode
          None => raise Protocol("a continuation with no message to continue")
        }
        body.write_bytesview(frame.payload)
        guard body.length() <= limit else {
          raise Protocol("message over \{limit} octets")
        }
        if frame.fin {
          return Some(assemble(opcode, body.to_bytes()))
        }
      }
    }
  }
  abort("unreachable")
}

///|
async fn WebSocket::wait_close(self : WebSocket) -> Unit {
  for ;; {
    match self.frame() {
      None => return
      Some(frame) => if frame.opcode is @frame.Close { return }
    }
  }
}

///|
pub async fn WebSocket::close(
  self : WebSocket,
  status? : Int32,
  reason? : String,
) -> Unit {
  guard !self.closed else { return }
  self.write(
    frame_of(true, @frame.Close, @frame.close(status.unwrap_or(1000), reason?)),
  )
  self.closed = true
  ignore(@async.with_timeout_opt(2000, () => self.wait_close()))
  self.conn.close()
}
