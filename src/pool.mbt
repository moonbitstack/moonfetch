// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// An idle HTTP/1.1 connection paired with the timestamp when it was returned to the pool.
priv struct IdleConn {
  conn : @tcp.Conn
  since : Int64
}

///|
/// Per-origin multi-protocol connection pool with idle TTL eviction and RFC 7838 `Alt-Svc` cache.
priv struct Pool {
  idle : Map[String, Array[IdleConn]]
  h2 : Map[String, H2]
  h3 : Map[String, H3]
  altsvc : Map[String, AltEntry]
  /// Origins whose QUIC handshake failed: they are spoken to over TCP from then on.
  no_h3 : Set[String]
  keep : Int32
  idle_timeout : Int64
  /// One dial at a time: without it concurrent requests open redundant sockets.
  dial : @async.Mutex
}

///|
fn Pool::new(keep : Int32, idle_timeout~ : Int64 = 90000L) -> Pool {
  let limits = @moonpool.Limits::new(
    size=keep,
    idle=keep,
    keep=@moondate.Span::new(millis=idle_timeout),
  )
  {
    idle: Map([]),
    h2: Map([]),
    h3: Map([]),
    altsvc: Map([]),
    no_h3: Set([]),
    keep: limits.size,
    idle_timeout,
    dial: @async.Mutex(),
  }
}

///|
/// Evict idle HTTP/1.1 connections older than `idle_timeout` across all origins.
fn Pool::evict(self : Pool, now_ms : Int64) -> Int32 {
  if self.idle_timeout <= 0L {
    return 0
  }
  let mut evicted = 0
  for key, conns in self.idle {
    let fresh : Array[IdleConn] = []
    for entry in conns {
      if now_ms - entry.since > self.idle_timeout {
        entry.conn.close()
        evicted += 1
      } else {
        fresh.push(entry)
      }
    }
    self.idle[key] = fresh
  }
  evicted
}

///|
/// The HTTP/2 connection for an origin, when it can still take work.
fn Pool::live(self : Pool, key : String) -> H2? {
  match self.h2.get(key) {
    Some(h2) if !h2.dead && !h2.going => Some(h2)
    Some(h2) => {
      self.forget(key, h2)
      None
    }
    None => None
  }
}

///|
fn Pool::keep_h2(self : Pool, key : String, h2 : H2) -> Unit {
  self.h2[key] = h2
}

///|
/// The HTTP/3 connection for an origin, when it can still take work.
fn Pool::live_h3(self : Pool, key : String) -> H3? {
  match self.h3.get(key) {
    Some(h3) if h3.live() => Some(h3)
    Some(h3) => {
      h3.close()
      self.h3.remove(key)
      None
    }
    None => None
  }
}

///|
fn Pool::keep_h3(self : Pool, key : String, h3 : H3) -> Unit {
  self.h3[key] = h3
}

///|
/// Drop an HTTP/3 connection that has failed or been told to go away.
fn Pool::forget_h3(self : Pool, key : String, h3 : H3) -> Unit {
  h3.close()
  self.no_h3.insert(key)
  if self.h3.get(key) is Some(kept) && physical_equal(kept, h3) {
    self.h3.remove(key)
  }
}

///|
fn Pool::refuse_h3(self : Pool, key : String) -> Unit {
  self.no_h3.insert(key)
}

///|
fn Pool::tried_h3(self : Pool, key : String) -> Bool {
  self.no_h3.contains(key)
}

///|
/// Take a non-expired idle connection for the origin, closing any stale ones encountered.
fn Pool::take(self : Pool, key : String, now_ms : Int64) -> @tcp.Conn? {
  match self.idle.get(key) {
    None => None
    Some(conns) => {
      while conns.pop() is Some(entry) {
        if self.idle_timeout > 0L && now_ms - entry.since > self.idle_timeout {
          entry.conn.close()
        } else {
          return Some(entry.conn)
        }
      }
      None
    }
  }
}

///|
/// Drop an HTTP/2 connection that has failed or been told to go away.
fn Pool::forget(self : Pool, key : String, h2 : H2) -> Unit {
  h2.dead = true
  if self.h2.get(key) is Some(kept) && physical_equal(kept, h2) {
    self.h2.remove(key)
  }
  h2.conn.close()
}

///|
/// Keep a connection for the next request to its origin, or close it when enough are kept.
fn Pool::checkin(
  self : Pool,
  key : String,
  conn : @tcp.Conn,
  now_ms : Int64,
) -> Unit {
  ignore(self.evict(now_ms))
  let conns = match self.idle.get(key) {
    Some(conns) => conns
    None => {
      let conns = []
      self.idle[key] = conns
      conns
    }
  }
  if conns.length() < self.keep {
    conns.push({ conn, since: now_ms, })
  } else {
    conn.close()
  }
}

///|
fn Pool::close(self : Pool) -> Unit {
  for _, conns in self.idle {
    for entry in conns {
      entry.conn.close()
    }
  }
  for _, h2 in self.h2 {
    h2.conn.close()
  }
  for _, h3 in self.h3 {
    h3.close()
  }
  self.idle.clear()
  self.h2.clear()
  self.h3.clear()
  self.altsvc.clear()
}
