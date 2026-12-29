// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Where the body of a `Stream` comes from.
priv enum StreamBody {
  Hay1(@tcp.Conn, H1, String, Pool)
  Hay2(H2, Int32)
  Hay3(H3, Int32)
  Finished
}

///|
/// A response whose body is read a piece at a time, with optional streaming decompression and
/// real-time expanded-byte bomb protection.
struct Stream {
  status_ : Int32
  reason_ : String
  version_ : String
  headers_ : Array[(String, String)]
  url_ : String
  timeout_ : Int32?
  limit_ : Int32
  decoder_ : Decoder?
  mut body_ : StreamBody
}

///|
pub fn Stream::status(self : Stream) -> Int32 {
  self.status_
}

///|
pub fn Stream::reason(self : Stream) -> String {
  self.reason_
}

///|
pub fn Stream::version(self : Stream) -> String {
  self.version_
}

///|
pub fn Stream::headers(self : Stream) -> Array[(String, String)] {
  self.headers_
}

///|
/// The first value of the header `name`, matched without regard to case.
pub fn Stream::header(self : Stream, name : StringView) -> String? {
  let want = name.to_owned().to_lower()
  for pair in self.headers_ {
    if pair.0 == want {
      return Some(pair.1)
    }
  }
  None
}

///|
pub fn Stream::url(self : Stream) -> String {
  self.url_
}

///|
/// Read the next piece, `None` once the body has been read to its end.
pub async fn Stream::next(self : Stream) -> Chunk? {
  match self.timeout_ {
    None => self.advance()
    Some(ms) =>
      match @async.with_timeout_opt(ms, () => self.advance()) {
        Some(piece) => piece
        None => {
          self.close()
          raise Timeout(limit=ms)
        }
      }
  }
}

///|
fn Stream::decode_chunk(self : Stream, raw : Bytes) -> Bytes raise {
  match self.decoder_ {
    None => raw
    Some(dec) => {
      errdefer self.close()
      dec.push(raw[:])
    }
  }
}

///|
fn Stream::finish_decoder(self : Stream) -> Bytes raise {
  match self.decoder_ {
    None => b""
    Some(dec) => {
      errdefer self.close()
      dec.finish()
    }
  }
}

///|
async fn Stream::advance(self : Stream) -> Chunk? {
  match self.body_ {
    Finished => None
    Hay1(conn, reader, key, pool) => {
      if reader.done {
        if reader.reusable {
          pool.checkin(key, conn, @async.now())
        } else {
          conn.close()
        }
        self.body_ = Finished
        let tail = self.finish_decoder()
        return if tail.length() > 0 { Some(Data(tail)) } else { None }
      }
      match reader.next() {
        Some(piece) =>
          match piece {
            Data(bytes) => {
              let out = self.decode_chunk(bytes)
              if out.length() == 0 {
                self.advance()
              } else {
                Some(Data(out))
              }
            }
            End(trailers) => {
              if reader.reusable {
                pool.checkin(key, conn, @async.now())
              } else {
                conn.close()
              }
              self.body_ = Finished
              let tail = self.finish_decoder()
              if tail.length() > 0 {
                Some(Data(tail))
              } else {
                Some(End(trailers))
              }
            }
          }
        None => {
          conn.close()
          self.body_ = Finished
          let tail = self.finish_decoder()
          if tail.length() > 0 {
            Some(Data(tail))
          } else {
            None
          }
        }
      }
    }
    Hay2(h2, id) =>
      for ;; {
        match h2.wait(id) {
          Body(piece) => {
            h2.acknowledge(id, piece.length())
            h2.flush()
            let out = self.decode_chunk(piece)
            if out.length() > 0 {
              return Some(Data(out))
            }
          }
          End(trailers) => {
            self.body_ = Finished
            let tail = self.finish_decoder()
            return if tail.length() > 0 {
              Some(Data(tail))
            } else {
              Some(End(trailers))
            }
          }
          Head(_, _) => ()
          Fail(code) => {
            self.body_ = Finished
            failed(code)
          }
        }
      }
    Hay3(h3, at) =>
      for ;; {
        match h3.wait(at) {
          Body(piece) => {
            let out = self.decode_chunk(piece)
            if out.length() > 0 {
              return Some(Data(out))
            }
          }
          End(trailers) => {
            self.body_ = Finished
            let tail = self.finish_decoder()
            return if tail.length() > 0 {
              Some(Data(tail))
            } else {
              Some(End(trailers))
            }
          }
          Head(_, _) => ()
          Fail(code) => {
            self.body_ = Finished
            failed(code)
          }
        }
      }
  }
}

///|
/// Read the rest of the body, refusing to hold more than `limit` octets.
pub async fn Stream::bytes(self : Stream, limit? : Int32) -> Bytes {
  let cap = limit.unwrap_or(self.limit_)
  let out = Buffer()
  let mut got = 0
  for ;; {
    match self.next() {
      Some(Data(piece)) => {
        got += piece.length()
        if got > cap {
          self.close()
          raise Exceeded(limit=cap, got~)
        }
        out.write_bytesview(piece)
      }
      Some(End(_)) | None => break
    }
  }
  out.to_bytes()
}

///|
/// The rest of the body as UTF-8 text; a malformed sequence reads as U+FFFD.
pub async fn Stream::text(self : Stream, limit? : Int32) -> String {
  @utf8.decode_lossy(self.bytes(limit?)[:])
}

///|
/// Give up the rest of the body.
pub fn Stream::close(self : Stream) -> Unit {
  match self.body_ {
    Finished => ()
    Hay1(conn, _, _, _) => conn.close()
    Hay2(h2, id) => h2.abandon(id)
    Hay3(h3, at) => h3.abandon(at)
  }
  self.body_ = Finished
}
