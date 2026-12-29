// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// The `Accept-Encoding` value sent when automatic compression is enabled.
let accept_encodings : String = "gzip, deflate, br, zstd"

///|
/// Open a streaming decompressor for one HTTP `Content-Encoding` token.
///
/// Returns `None` for `identity` or any unrecognized coding so callers leave the bytes intact.
fn open_decompressor(
  coding : String,
  limit : Int32,
) -> &@moonzip.StreamDecompressor? {
  match coding {
    "gzip" | "x-gzip" => Some(@gzip.Reader::new(limit~))
    "deflate" => Some(@zlib.Reader::new(limit~))
    "br" => Some(@brotli.Reader::new(limit~))
    "zstd" => Some(@zstd.Reader::new(limit~))
    _ => None
  }
}

///|
/// Parse a `Content-Encoding` header value into normalized lower-case coding tokens.
fn parse_codings(headers : Array[(String, String)]) -> Array[String] {
  guard headers.iter().find_first(h => h.0.to_lower() == "content-encoding")
    is Some((_, value)) else {
    return []
  }
  value
  .split(",")
  .map(c => c.trim(chars=" \t").to_owned().to_lower())
  .filter(c => c != "" && c != "identity")
  .collect()
}

///|
/// Stream a single `BytesView` through `dec` in bounded slices, halting the moment total output
/// exceeds `limit`.
fn pump_decompressor(
  dec : &@moonzip.StreamDecompressor,
  input : BytesView,
  limit : Int32,
  allow_raw_deflate~ : Bool,
) -> Bytes raise {
  let out = Buffer()
  let mut produced = 0
  let step = 16384
  let mut pos = 0
  while pos < input.length() {
    let end = if pos + step < input.length() {
      pos + step
    } else {
      input.length()
    }
    let piece = dec.push(input[pos:end]) catch {
      @moonzip.Refused::Exceeded(limit=lim) =>
        raise Exceeded(limit=lim, got=produced + 1)
      e =>
        if allow_raw_deflate {
          return pump_raw_deflate(input, limit)
        } else {
          raise e
        }
    }
    produced += piece.length()
    if produced > limit {
      raise Exceeded(limit~, got=produced)
    }
    if piece.length() > 0 {
      out.write_bytesview(piece)
    }
    pos = end
  }
  let tail = dec.finish() catch {
    @moonzip.Refused::Exceeded(limit=lim) =>
      raise Exceeded(limit=lim, got=produced + 1)
    e =>
      if allow_raw_deflate {
        return pump_raw_deflate(input, limit)
      } else {
        raise e
      }
  }
  produced += tail.length()
  if produced > limit {
    raise Exceeded(limit~, got=produced)
  }
  if tail.length() > 0 {
    out.write_bytesview(tail)
  }
  out.to_bytes()
}

///|
/// Some servers send bare RFC 1951 DEFLATE for `Content-Encoding: deflate` instead of zlib.
fn pump_raw_deflate(input : BytesView, limit : Int32) -> Bytes raise {
  let dec = @deflate.Reader::new(limit~)
  pump_decompressor(dec, input, limit, allow_raw_deflate=false)
}

///|
/// Undo `Content-Encoding` layers in reverse order (RFC 9110 §8.4) with streaming bomb guard.
///
/// Supports `gzip`, `deflate` (zlib or bare DEFLATE), `br`, and `zstd`. Stops immediately and
/// raises `Refused::Exceeded` if the expanded output passes `limit`.
pub fn decode_body(
  headers : Array[(String, String)],
  body : Bytes,
  limit~ : Int32 = limits.decompress,
) -> (Array[(String, String)], Bytes) raise {
  let codings = parse_codings(headers)
  guard codings.length() > 0 && body.length() > 0 else {
    return (headers, body)
  }
  for coding in codings {
    guard open_decompressor(coding, limit) is Some(_) else {
      return (headers, body)
    }
  }
  let mut out = body
  for i = codings.length() - 1; i >= 0; i = i - 1 {
    let coding = codings[i]
    let dec = open_decompressor(coding, limit).unwrap()
    out = pump_decompressor(
      dec,
      out[:],
      limit,
      allow_raw_deflate=coding == "deflate",
    )
  }
  (without(headers, ["content-encoding", "content-length"]), out)
}

///|
fn decoded(
  headers : Array[(String, String)],
  body : Bytes,
  limit~ : Int32 = limits.decompress,
) -> (Array[(String, String)], Bytes) raise {
  decode_body(headers, body, limit~)
}

///|
/// Incremental multi-layer stream decoder enforcing `limit` on expanded bytes.
priv struct Decoder {
  layers : Array[&@moonzip.StreamDecompressor]
  limit : Int32
  mut produced : Int32
}

///|
/// Build a streaming decoder for `headers`, or `None` if no supported coding applies.
fn Decoder::for_headers(
  headers : Array[(String, String)],
  limit : Int32,
) -> Decoder? {
  let codings = parse_codings(headers)
  guard codings.length() > 0 else { return None }
  let layers : Array[&@moonzip.StreamDecompressor] = []
  for i = codings.length() - 1; i >= 0; i = i - 1 {
    match open_decompressor(codings[i], limit) {
      Some(dec) => layers.push(dec)
      None => return None
    }
  }
  Some({ layers, limit, produced: 0, })
}

///|
fn Decoder::push(self : Decoder, chunk : BytesView) -> Bytes raise {
  let mut data = chunk.to_owned()
  for layer in self.layers {
    data = layer.push(data[:]) catch {
      @moonzip.Refused::Exceeded(limit=lim) =>
        raise Exceeded(limit=lim, got=self.produced + 1)
      e => raise e
    }
  }
  self.produced += data.length()
  if self.produced > self.limit {
    raise Exceeded(limit=self.limit, got=self.produced)
  }
  data
}

///|
fn Decoder::finish(self : Decoder) -> Bytes raise {
  let mut data = b""
  for layer in self.layers {
    let pushed = if data.length() > 0 {
      layer.push(data[:]) catch {
        @moonzip.Refused::Exceeded(limit=lim) =>
          raise Exceeded(limit=lim, got=self.produced + 1)
        e => raise e
      }
    } else {
      b""
    }
    let tail = layer.finish() catch {
      @moonzip.Refused::Exceeded(limit=lim) =>
        raise Exceeded(limit=lim, got=self.produced + 1)
      e => raise e
    }
    data = if pushed.length() == 0 {
      tail
    } else if tail.length() == 0 {
      pushed
    } else {
      pushed + tail
    }
  }
  self.produced += data.length()
  if self.produced > self.limit {
    raise Exceeded(limit=self.limit, got=self.produced)
  }
  data
}
