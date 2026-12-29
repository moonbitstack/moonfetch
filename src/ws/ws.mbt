// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

// A WebSocket client: RFC 6455, RFC 7692 (permessage-deflate), RFC 8441/9220 Extended CONNECT.

///|
let guid : String = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

///|
let limit : Int32 = 16 << 20

///|
/// A message on a WebSocket.
pub(all) enum Message {
  Text(String)
  Binary(Bytes)
  Close(status~ : Int32, reason~ : Bytes)
}

///|
/// What the WebSocket client refuses.
pub(all) suberror Refused {
  Handshake(status~ : Int32, reason~ : String)
  Protocol(String)
}

///|
/// A WebSocket, open and ready.
struct WebSocket {
  conn : @tcp.Conn
  mut held : Buffer
  protocol_ : String?
  pmd_reader : @pmd.Reader?
  pmd_writer : @pmd.Writer?
  heartbeat_ms : Int32?
  mut closed : Bool
}

///|
/// The subprotocol the server chose, if any.
pub fn WebSocket::protocol(self : WebSocket) -> String? {
  self.protocol_
}

///|
/// Whether `permessage-deflate` compression was negotiated.
pub fn WebSocket::compressed(self : WebSocket) -> Bool {
  self.pmd_reader is Some(_)
}

///|
/// Whether the connection has been closed.
pub fn WebSocket::is_closed(self : WebSocket) -> Bool {
  self.closed
}

///|
/// Build HTTP/2 (RFC 8441) / HTTP/3 (RFC 9220) Extended `CONNECT` headers for WebSocket tunneling.
pub fn extended_connect_headers(
  authority : String,
  path : String,
  scheme~ : String = "https",
  protocols~ : Array[String] = [],
  headers~ : Array[(String, String)] = [],
) -> Array[(String, String)] {
  let out : Array[(String, String)] = [
    (":method", "CONNECT"),
    (":protocol", "websocket"),
    (":scheme", scheme),
    (":authority", authority),
    (":path", if path == "" { "/" } else { path }),
    ("sec-websocket-version", "13"),
  ]
  if protocols.length() > 0 {
    out.push(("sec-websocket-protocol", protocols.join(", ")))
  }
  for pair in headers {
    out.push((pair.0.to_lower(), pair.1))
  }
  out
}

///|
fn parse(text : StringView) -> (@moonurl.Url, Bool) raise @moonfetch.Refused {
  let raw = text.to_owned()
  let (rest, secure) = if raw.has_prefix("wss://") {
    ("https://" + raw[6:].to_owned(), true)
  } else if raw.has_prefix("ws://") {
    ("http://" + raw[5:].to_owned(), false)
  } else {
    raise @moonfetch.Url("\{raw}: not ws or wss")
  }
  let url = @moonurl.Url::decode(rest) catch {
    _ => raise @moonfetch.Url("\{raw}: does not parse")
  }
  guard url.host is Some(host) && host != "" else {
    raise @moonfetch.Url("\{raw}: no host")
  }
  (url, secure)
}

///|
fn target(url : @moonurl.Url) -> String {
  let path = if url.path == "" { "/" } else { url.path }
  match url.query {
    Some(q) if q != "" => path + "?" + q
    _ => path
  }
}

///|
fn accept(key : String) -> String {
  @base64.encode(@sha1.hash(@utf8.encode(key + guid)))
}

///|
/// Open a WebSocket with optional `permessage-deflate` compression and heartbeat timeout.
pub async fn connect(
  client : @moonfetch.Client,
  url : StringView,
  headers? : Array[(String, String)],
  protocols? : Array[String],
  timeout? : Int32,
  compress~ : Bool = false,
  heartbeat_ms? : Int32,
) -> WebSocket {
  let (parsed, _secure) = parse(url)
  let authority = parsed.authority().unwrap_or("")
  let key = @base64.encode(@moonseed.bytes(16, @system.source))
  let head = StringBuilder()
  head.write_string("GET \{target(parsed)} HTTP/1.1\r\n")
  head.write_string("Host: \{authority}\r\n")
  head.write_string("Upgrade: websocket\r\n")
  head.write_string("Connection: Upgrade\r\n")
  head.write_string("Sec-WebSocket-Key: \{key}\r\n")
  head.write_string("Sec-WebSocket-Version: 13\r\n")
  if compress {
    let offer = @pmd.defaults.encode(role=@pmd.Role::Client)
    head.write_string("Sec-WebSocket-Extensions: \{offer}\r\n")
  }
  match protocols {
    Some(list) if list.length() > 0 =>
      head.write_string("Sec-WebSocket-Protocol: \{list.join(", ")}\r\n")
    _ => ()
  }
  for pair in headers.unwrap_or([]) {
    head.write_string("\{pair.0}: \{pair.1}\r\n")
  }
  head.write_string("\r\n")
  let request = head.to_string()
  let scheme = if parsed.scheme is Some("https") { "https" } else { "http" }
  let run = () => {
    let conn = client.connect("\{scheme}://\{authority}\{target(parsed)}")
    open(conn, request, key, compress~, heartbeat_ms?)
  }
  match timeout {
    None => run()
    Some(ms) =>
      match @async.with_timeout_opt(ms, run) {
        Some(socket) => socket
        None => raise @moonfetch.Timeout(limit=ms)
      }
  }
}

///|
async fn open(
  conn : @tcp.Conn,
  request : String,
  key : String,
  compress~ : Bool,
  heartbeat_ms? : Int32,
) -> WebSocket {
  conn.write(@utf8.encode(request))
  let held = Buffer()
  for ;; {
    if held.to_bytes().find(b"\r\n\r\n") is Some(_) {
      break
    }
    guard held.length() < 65536 else {
      raise Protocol("handshake head too long")
    }
    match conn.read_some(max_len=16384) {
      Some(data) => held.write_bytesview(data)
      None => raise Protocol("closed during the handshake")
    }
  }
  let bytes = held.to_bytes()
  let at = bytes.find(b"\r\n\r\n").unwrap()
  let head = @utf8.decode_lossy(bytes[0:at][:])
  let mut status = 0
  let fields : Array[(String, String)] = []
  for i, line in head.split("\r\n").to_array() {
    if i == 0 {
      status = match line.split_once(" ") {
        Some((_, rest)) =>
          match rest.split_once(" ") {
            Some((code, _)) => @string.parse_int(code) catch { _ => 0 }
            None => 0
          }
        None => 0
      }
    } else if line.length() > 0 {
      match line.split_once(":") {
        Some((name, value)) =>
          fields.push(
            (name.to_owned().to_lower(), value.trim(chars=" ").to_owned()),
          )
        None => ()
      }
    }
  }
  guard status == 101 else { raise Handshake(status~, reason=head) }
  fn field(name : String) -> String? {
    for pair in fields {
      if pair.0 == name {
        return Some(pair.1)
      }
    }
    None
  }
  let wrong = "the server's Sec-WebSocket-Accept does not match"
  match field("sec-websocket-accept") {
    Some(value) => if value != accept(key) { raise Protocol(wrong) }
    None => raise Protocol(wrong)
  }
  let protocol_ = field("sec-websocket-protocol")
  let agreed_pmd : @pmd.Extension? = if compress {
    match field("sec-websocket-extensions") {
      Some(ext_hdr) => @pmd.Extension::agree(@pmd.offers(ext_hdr[:])[:])
      None => None
    }
  } else {
    None
  }
  let pmd_reader = agreed_pmd.map(ext => {
    @pmd.Reader::new(extension=ext, role=@pmd.Role::Client, limit~)
  })
  let pmd_writer = agreed_pmd.map(ext => {
    @pmd.Writer::new(extension=ext, role=@pmd.Role::Client)
  })
  let rest = Buffer()
  rest.write_bytesview(bytes[at + 4:])
  {
    conn,
    held: rest,
    protocol_,
    pmd_reader,
    pmd_writer,
    heartbeat_ms,
    closed: false,
  }
}
