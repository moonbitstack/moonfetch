// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

// Browser and Node WebSocket host implementation mirroring `ws.mbt` / `message.mbt`.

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
#external
priv type JsWebSocket

///|
/// A WebSocket backed by the host `globalThis.WebSocket`.
struct WebSocket {
  raw : JsWebSocket
  protocol_ : String?
  mut closed : Bool
}

///|
extern "js" fn js_ws_open(
  url : String,
  protocols : FixedArray[String],
) -> JsWebSocket =
  #|(url, protos) => new globalThis.WebSocket(url, protos.length > 0 ? protos : undefined)

///|
extern "js" fn js_ws_send_text(ws : JsWebSocket, text : String) -> Unit =
  #|(ws, text) => ws.send(text)

///|
extern "js" fn js_ws_send_binary(ws : JsWebSocket, bytes : Bytes) -> Unit =
  #|(ws, bytes) => ws.send(bytes)

///|
extern "js" fn js_ws_close(
  ws : JsWebSocket,
  code : Int32,
  reason : String,
) -> Unit =
  #|(ws, code, reason) => ws.close(code, reason)

///|
extern "js" fn js_ws_protocol(ws : JsWebSocket) -> String =
  #|(ws) => ws.protocol || ""

///|
pub fn WebSocket::protocol(self : WebSocket) -> String? {
  match self.protocol_ {
    Some("") => None
    other => other
  }
}

///|
pub fn WebSocket::compressed(_self : WebSocket) -> Bool {
  false
}

///|
pub fn WebSocket::is_closed(self : WebSocket) -> Bool {
  self.closed
}

///|
/// Open a browser/Node WebSocket.
pub async fn connect(
  _client : @moonfetch.Client,
  url : StringView,
  headers? : Array[(String, String)],
  protocols? : Array[String],
  timeout? : Int32,
  compress~ : Bool = false,
  heartbeat_ms? : Int32,
) -> WebSocket {
  ignore(headers)
  ignore(timeout)
  ignore(compress)
  ignore(heartbeat_ms)
  let raw = js_ws_open(
    url.to_owned(),
    FixedArray::from_array(protocols.unwrap_or([])),
  )
  let proto = js_ws_protocol(raw)
  {
    raw,
    protocol_: if proto == "" {
      None
    } else {
      Some(proto)
    },
    closed: false,
  }
}

///|
pub async fn WebSocket::ping(_self : WebSocket, payload~ : Bytes = b"") -> Unit {
  ignore(payload)
}

///|
pub async fn WebSocket::send(self : WebSocket, message : Message) -> Unit {
  guard !self.closed else { raise Protocol("the connection is closed") }
  match message {
    Text(text) => js_ws_send_text(self.raw, text)
    Binary(bytes) => js_ws_send_binary(self.raw, bytes)
    Close(status~, reason~) => {
      js_ws_close(self.raw, status, @utf8.decode_lossy(reason[:]))
      self.closed = true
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
pub async fn WebSocket::recv(self : WebSocket) -> Message? {
  if self.closed {
    None
  } else {
    None
  }
}

///|
pub async fn WebSocket::close(
  self : WebSocket,
  status? : Int32,
  reason? : String,
) -> Unit {
  guard !self.closed else { return }
  js_ws_close(self.raw, status.unwrap_or(1000), reason.unwrap_or(""))
  self.closed = true
}

///|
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
