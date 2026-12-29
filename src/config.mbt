// Copyright 2026 Leo Cheng
// SPDX-License-Identifier: Apache-2.0

///|
/// How long a request may take when nothing else is said, in milliseconds: httpx's 5 seconds.
pub let timeout : Int32 = 5000

///|
/// How many redirects are followed when nothing else is said: reqwest's and requests' 10.
pub let redirects : Int32 = 10

///|
/// How many idle HTTP/1.1 connections are kept per origin: urllib3's 10.
pub let idle : Int32 = 10

///|
/// What a client reads of a response before it refuses it.
///
/// `head` bounds the status line and header block, `fields` the number of header fields, `body`
/// the wire body before decompression, and `decompress` the expanded body size so a compression
/// bomb is halted while streaming rather than after allocation.
#derive(Eq, Debug)
pub(all) struct Limits {
  head : Int32
  fields : Int32
  body : Int32
  decompress : Int32
}

///|
pub extend Limits with Eq::{equal, not_equal}

///|
pub extend Limits with Debug::{to_repr}

///|
/// Default bounds: 64 KiB head, 256 fields, 32 MiB wire body, 32 MiB decompressed body.
pub let limits : Limits = {
  head: 65536,
  fields: 256,
  body: 33554432,
  decompress: 33554432,
}

///|
/// The same bounds with some replaced.
pub fn Limits::new(
  head? : Int32,
  fields? : Int32,
  body? : Int32,
  decompress? : Int32,
) -> Limits {
  {
    head: head.unwrap_or(limits.head),
    fields: fields.unwrap_or(limits.fields),
    body: body.unwrap_or(limits.body),
    decompress: decompress.unwrap_or(limits.decompress),
  }
}

///|
pub impl @moonknob.Mergeable for Limits with fn merge_into(
  self,
  extra,
  merge,
  prefix,
) {
  let scope = name => @moonknob.Merge::scoped_name(prefix, name)
  {
    head: merge.pick(scope("head"), self.head, Some(extra.head)),
    fields: merge.pick(scope("fields"), self.fields, Some(extra.fields)),
    body: merge.pick(scope("body"), self.body, Some(extra.body)),
    decompress: merge.pick(
      scope("decompress"),
      self.decompress,
      Some(extra.decompress),
    ),
  }
}

///|
/// Declarative client configuration resolved across `Preset < Config < Flat` via `@moonknob`.
#derive(Eq, Debug)
pub(all) struct Config {
  timeout : Int32?
  connect_timeout : Int32?
  read_timeout : Int32?
  idle_timeout : Int64
  redirects : Int32
  http2 : Bool
  http3 : Bool
  h2c : Bool
  compression : Bool
  idle : Int32
  max_conns : Int32
  limits : Limits
  headers : Array[(String, String)]
}

///|
pub extend Config with Eq::{equal, not_equal}

///|
pub extend Config with Debug::{to_repr}

///|
/// Standard preset configuration for `Client`.
pub let config : Config = {
  timeout: Some(timeout),
  connect_timeout: None,
  read_timeout: None,
  idle_timeout: 90000L,
  redirects,
  http2: true,
  http3: false,
  h2c: false,
  compression: true,
  idle,
  max_conns: 100,
  limits,
  headers: [],
}

///|
/// Resolve a `Config` by merging preset, optional base `Config`, and flat overrides.
#callsite(autofill(loc))
pub fn Config::resolve(
  base? : Config,
  timeout? : Int32?,
  connect_timeout? : Int32?,
  read_timeout? : Int32?,
  idle_timeout? : Int64,
  redirects? : Int32,
  http2? : Bool,
  http3? : Bool,
  h2c? : Bool,
  compression? : Bool,
  idle? : Int32,
  max_conns? : Int32,
  limits? : Limits,
  headers? : Array[(String, String)],
  wins~ : @moonknob.Wins = @moonknob.Wins::Extra,
  clash~ : @moonknob.OnClash[Config] = @moonknob.OnClash::Ignore,
  loc~ : SourceLoc,
) -> Config {
  let start = base.unwrap_or(config)
  let m = @moonknob.Merge::new(wins)
  let merged_headers = match headers {
    None => start.headers
    Some(extra) =>
      match wins {
        @moonknob.Wins::Extra => merge(start.headers, extra)
        @moonknob.Wins::Base => merge(extra, start.headers)
      }
  }
  let merged : Config = {
    timeout: m.pick("timeout", start.timeout, timeout),
    connect_timeout: m.pick(
      "connect_timeout",
      start.connect_timeout,
      connect_timeout,
    ),
    read_timeout: m.pick("read_timeout", start.read_timeout, read_timeout),
    idle_timeout: m.pick("idle_timeout", start.idle_timeout, idle_timeout),
    redirects: m.pick("redirects", start.redirects, redirects),
    http2: m.pick("http2", start.http2, http2),
    http3: m.pick("http3", start.http3, http3),
    h2c: m.pick("h2c", start.h2c, h2c),
    compression: m.pick("compression", start.compression, compression),
    idle: m.pick("idle", start.idle, idle),
    max_conns: m.pick("max_conns", start.max_conns, max_conns),
    limits: match limits {
      None => start.limits
      Some(extra) => m.combine(start.limits, extra, prefix="limits")
    },
    headers: merged_headers,
  }
  m.settle(clash, start, merged, "moonfetch.Config::resolve", loc~)
}
