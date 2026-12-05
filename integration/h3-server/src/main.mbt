// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// Eight mebibytes of a repeating pattern, which is more than one stream's receive window and
/// more than the connection's, so a client can only have it if it opens both again as it reads.
fn big() -> Bytes {
  let pattern = Buffer(capacity=256)
  for i in 0..<256 {
    pattern.write_byte(i.to_byte())
  }
  let one = pattern.to_bytes()
  let out = Buffer(capacity=8 * 1024 * 1024)
  for _ in 0..<32768 {
    out.write_bytesview(one)
  }
  out.to_bytes()
}

///|
/// The routes the live cases of moonfetch ask for: a greeting, an echo of what arrived, a
/// redirect, and a body larger than the receive windows. The certificate is the fixture root's,
/// so the client trusts it without a switch.
async fn app(
  scope : @moonasgi.Scope,
  receive : @moonasgi.Receive,
  send : @moonasgi.Send,
) -> Unit {
  guard scope is Http(http) else { return }
  let greet = (status : Int32, body : Bytes) => {
    send(
      @moonasgi.Event::HttpResponseStart(
        status~,
        headers=[("content-type", "text/plain")],
        trailers=false,
      ),
    )
    send(@moonasgi.Event::HttpResponseBody(body~, more_body=false))
  }
  match http.path {
    "/" => greet(200, @utf8.encode("hello over h3\n"))
    "/big" => greet(200, big())
    "/away" => {
      send(
        @moonasgi.Event::HttpResponseStart(
          status=302,
          headers=[("location", "/")],
          trailers=false,
        ),
      )
      send(@moonasgi.Event::HttpResponseBody(body=b"", more_body=false))
    }
    _ => {
      let mut size = 0
      for ;; {
        guard receive() is HttpRequest(body~, more_body~) else { return }
        size = size + body.length()
        if !more_body {
          break
        }
      }
      let line = "{\"method\":\"\{http.http_method}\",\"path\":\"\{http.path}\",\"size\":\{size}}"
      send(
        @moonasgi.Event::HttpResponseStart(
          status=200,
          headers=[("content-type", "application/json")],
          trailers=false,
        ),
      )
      send(
        @moonasgi.Event::HttpResponseBody(
          body=@utf8.encode(line),
          more_body=false,
        ),
      )
    }
  }
}

///|
/// Serve until killed on the port `MOONFETCH_H3_PORT` names, 12000 by default.
async fn main {
  let port = match @env.get_env_var("MOONFETCH_H3_PORT") {
    Some(text) => @string.parse_int(text) catch { _ => 12000 }
    None => 12000
  }
  println("serving HTTP/1.1, HTTP/2 and HTTP/3 on \{port}")
  let cert = @serve.TlsCert::Pem(
    certificate_file="certs/cert.pem",
    private_key_file="certs/key.pem",
    password=None,
  )

  @quic.serve_config(app, @mooncat.Config::new(port~), cert)
}
