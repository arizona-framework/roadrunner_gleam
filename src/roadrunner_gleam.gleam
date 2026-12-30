//// Run Gleam handlers on roadrunner.
////
//// ```gleam
//// import gleam/erlang/process
//// import roadrunner_gleam
//// import roadrunner_gleam/request.{type Request}
//// import roadrunner_gleam/response.{type Response}
////
//// pub fn main() {
////   let assert Ok(_) =
////     roadrunner_gleam.new(handle)
////     |> roadrunner_gleam.port(8080)
////     |> roadrunner_gleam.start
////   process.sleep_forever()
//// }
////
//// fn handle(request: Request) -> Response {
////   case request.path_segments(request) {
////     [] -> response.text("hello, roadrunner!")
////     _ -> response.new(404)
////   }
//// }
//// ```

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import roadrunner_gleam/request.{type Request}
import roadrunner_gleam/response.{type Response}
import roadrunner_gleam/tls.{type Tls}

/// How to run a listener, built with `new` and the functions that follow it.
pub opaque type Builder {
  Builder(
    handler: fn(Request) -> Response,
    port: Int,
    ip: Option(String),
    name: Option(String),
    protocols: Option(Protocols),
    tls: Option(Tls),
    compress: Bool,
    log_crash_values: Bool,
    options: Dict(Atom, Dynamic),
  )
}

/// The protocols a listener serves over TCP, and no others. HTTP/3 runs over
/// UDP and is added with `tls.http3`.
pub type Protocols {
  /// HTTP/1.1. With `tls`, a client that speaks only HTTP/2 is refused.
  Http1Only
  /// HTTP/2. With `tls`, a client that speaks only HTTP/1.1 is refused.
  /// Without it, clients must open with HTTP/2 straight away, known as h2c
  /// with prior knowledge, which browsers don't do. WebSocket sessions need
  /// HTTP/1.1, so there are none.
  Http2Only
  /// Both on the one port. With `tls`, a client that speaks HTTP/2 gets it.
  /// Without it, a connection that opens with HTTP/2 straight away is
  /// HTTP/2, and any other is HTTP/1.1.
  Http1AndHttp2
}

/// A started listener.
pub opaque type Listener {
  Listener(name: Atom)
}

/// A listener on port 4000 of every interface, over plain HTTP/1.1.
pub fn new(handler: fn(Request) -> Response) -> Builder {
  Builder(
    handler:,
    port: 4000,
    ip: None,
    name: None,
    protocols: None,
    tls: None,
    compress: False,
    log_crash_values: False,
    options: dict.new(),
  )
}

/// The port to listen on. `0` picks a free one; read it with
/// `listener_port`.
pub fn port(builder: Builder, port: Int) -> Builder {
  Builder(..builder, port:)
}

/// The address to listen on, such as `"127.0.0.1"` or `"::1"`.
pub fn bind(builder: Builder, ip: String) -> Builder {
  Builder(..builder, ip: Some(ip))
}

/// The name the listener is registered under. Defaults to one built from
/// the port. Give each listener its own name when you run several on
/// port `0`.
pub fn name(builder: Builder, name: String) -> Builder {
  Builder(..builder, name: Some(name))
}

/// The protocols to serve over TCP. Defaults to `Http1Only`, and to
/// `Http1AndHttp2` with TLS, set with `tls` or with `option("tls", ..)`.
pub fn protocols(builder: Builder, protocols: Protocols) -> Builder {
  Builder(..builder, protocols: Some(protocols))
}

/// Serve over TLS, with the certificate and settings built with
/// `roadrunner_gleam/tls`.
pub fn tls(builder: Builder, tls: Tls) -> Builder {
  Builder(..builder, tls: Some(tls))
}

/// Compress responses with `gzip` or `deflate`, as the client's
/// `accept-encoding` allows. Complete bodies of 860 bytes or more are
/// compressed, and chunked bodies are compressed as they go. Responses that
/// already have a `content-encoding`, and file, push and WebSocket
/// responses, are sent as they are.
pub fn compress(builder: Builder) -> Builder {
  Builder(..builder, compress: True)
}

/// The most bytes a request body may have. A larger one is answered with a
/// `413`, or, with `read_body_on_demand`, its read fails with `BodyTooLarge`
/// and the handler picks the status. Defaults to `10_485_760` (10 MB). It
/// bounds uploads to a Wisp app too, before Wisp's own limit for files.
pub fn max_content_length(builder: Builder, bytes: Int) -> Builder {
  option(builder, "max_content_length", dynamic.int(bytes))
}

/// The most connections open at once, at least 1. One more is closed without
/// a response, and over HTTP/3 it gets no answer at all. Defaults to `16_384`.
/// The system's limit on open files counts too, where it is lower.
pub fn max_clients(builder: Builder, connections: Int) -> Builder {
  option(builder, "max_clients", dynamic.int(connections))
}

/// The most HTTP/2 and HTTP/3 requests handled at once, at least 1, over all
/// connections: there, one connection carries many. No limit by default.
/// One more is refused before the handler runs, without a status, and
/// clients may try it again.
///
/// HTTP/1.1 requests don't count, and a listener without TLS serves nothing
/// else by default: `max_clients` bounds those, as each has a connection of
/// its own. Roadrunner's `overload_mode`, set with `option`, can make
/// requests wait instead, or count HTTP/1.1 too.
pub fn max_concurrent_requests(builder: Builder, requests: Int) -> Builder {
  option(builder, "max_concurrent_requests", dynamic.int(requests))
}

/// How long a client may take to send a request, in milliseconds. Defaults
/// to `30_000`. It never stops a handler.
///
/// Over HTTP/1.1 it is for the first request of a connection; later ones
/// have `keep_alive_timeout`. Over HTTP/2 and HTTP/3 a body read before the
/// handler runs has the longer of the two. With `read_body_on_demand` it
/// bounds reading the body as well, so slow uploads need more.
pub fn request_timeout(builder: Builder, milliseconds: Int) -> Builder {
  option(builder, "request_timeout", dynamic.int(milliseconds))
}

/// How long a connection may stay open without a request, in milliseconds.
/// Defaults to `60_000`, and is at least a second over HTTP/2 and HTTP/3. It
/// also closes an HTTP/2 connection that never sent a request.
pub fn keep_alive_timeout(builder: Builder, milliseconds: Int) -> Builder {
  option(builder, "keep_alive_timeout", dynamic.int(milliseconds))
}

/// Show the values in the log of a crash, such as the one that a `let assert`
/// did not match. By default `redacted` stands in their place. The message of
/// a `panic` is logged either way.
///
/// For development only: the log can then hold cookies, tokens and passwords.
///
/// ```gleam
/// roadrunner_gleam.new(handle)
/// |> roadrunner_gleam.log_crash_values
/// |> roadrunner_gleam.start
/// ```
pub fn log_crash_values(builder: Builder) -> Builder {
  Builder(..builder, log_crash_values: True)
}

/// Leave request bodies unread until the handler reads them with
/// `request.read_body` or `request.read_chunk`, so large uploads can be
/// read in pieces. The handler runs as soon as the headers are in; a body
/// larger than `max_content_length` fails its read with `BodyTooLarge`.
/// Over HTTP/1.1, a client that sent `expect: 100-continue` with a declared
/// length over the limit gets a `413` without the handler running.
pub fn read_body_on_demand(builder: Builder) -> Builder {
  option(builder, "body_buffering", atom_dynamic("manual"))
}

/// The most heap, in words, a connection keeps between requests. After
/// each request a connection keeps the heap that request needed, up to
/// `max`, so the next one starts at that size instead of growing it again
/// through several garbage collections: a handler that builds sizeable
/// responses, such as JSON, collects far less. HTTP/2 and HTTP/3 streams
/// start at the size their connection learned, and WebSocket sessions
/// default to it (see `websocket.heap_floor`). On by default with
/// `max: 46422` (about 360 KB).
pub fn heap_floor(builder: Builder, max max: Int) -> Builder {
  option(
    builder,
    "handler_spawn",
    dynamic.properties([
      #(
        atom_dynamic("heap_floor"),
        dynamic.properties([#(atom_dynamic("max"), dynamic.int(max))]),
      ),
    ]),
  )
}

/// Turn the heap floor off, for connections, streams and, unless a session
/// sets its own, WebSocket sessions: each request grows the heap from the
/// connection's starting size again.
pub fn no_heap_floor(builder: Builder) -> Builder {
  option(
    builder,
    "handler_spawn",
    dynamic.properties([#(atom_dynamic("heap_floor"), dynamic.bool(False))]),
  )
}

/// Set any other roadrunner listener option, such as `send_timeout` or
/// `rate_limit`. See `roadrunner_listener:opts()` in roadrunner's docs for
/// the full list. It overrides what the functions above set, except `routes`,
/// which carries the handler. The functions for limits, timeouts, request
/// bodies and the heap floor set options themselves: there, the last call
/// wins. `"log"` and `log_crash_values` go together.
///
/// `"tls"` takes any `ssl` option. It replaces every TLS setting, so with the
/// `tls` function as well `start` returns an error, rather than drop a
/// certificate asked of clients. The listener serves HTTP/1.1 and HTTP/2
/// then, as with `tls`. For HTTP/3 too, set `"protocols"` to `http1`, `http2`
/// and `http3`. Without TLS, `http3` there is an error from `start`. On
/// Erlang/OTP 27, a wrong password for the key set here shows only when
/// clients connect; with `tls.password`, `start` returns an error.
pub fn option(builder: Builder, name: String, value: Dynamic) -> Builder {
  let options = dict.insert(builder.options, atom.create(name), value)
  Builder(..builder, options:)
}

/// Start the listener, linked to the calling process. A listener that
/// cannot start, such as on a port already in use, returns an error and
/// leaves the caller running.
pub fn start(
  builder: Builder,
) -> Result(actor.Started(Listener), actor.StartError) {
  case listener_options(builder) {
    Ok(options) -> {
      let name = listener_name(builder)
      case start_link(name, options) {
        Ok(pid) -> Ok(actor.Started(pid:, data: Listener(name:)))
        Error(reason) -> Error(actor.InitFailed(reason))
      }
    }
    Error(reason) -> Error(actor.InitFailed(reason))
  }
}

/// A child specification to start the listener under a `gleam/otp`
/// supervisor.
pub fn supervised(
  builder: Builder,
) -> supervision.ChildSpecification(Listener) {
  supervision.worker(fn() { start(builder) })
}

/// The TCP port the listener is bound to.
pub fn listener_port(listener: Listener) -> Int {
  ffi_listener_port(listener.name)
}

/// The UDP port the listener serves HTTP/3 on. Fails when it serves no
/// HTTP/3.
pub fn listener_quic_port(listener: Listener) -> Result(Int, Nil) {
  ffi_listener_quic_port(listener.name)
}

/// Stop the listener and close its port, without waiting for open
/// connections. They finish the requests they are on and close; WebSocket
/// sessions and pushes get `Draining` with nothing remaining, and those that
/// ignore it run on. HTTP/3 connections close at once instead, cutting the
/// requests they are on. Use `drain` to let requests finish and be sure all
/// are gone. Stopping a listener already stopped does nothing. A supervised
/// listener is started again by its supervisor.
pub fn stop(listener: Listener) -> Nil {
  ffi_stop(listener.name)
}

/// Stop accepting connections, ask open ones to finish, and stop the
/// listener once they are gone or after `timeout` milliseconds, when the
/// rest are closed. Fails with how many were still open at the timeout.
///
/// A supervised listener exits after the drain, so its supervisor starts it
/// again unless it is shut down too. Draining a listener already stopped
/// succeeds at once.
pub fn drain(listener: Listener, timeout: Int) -> Result(Nil, Int) {
  ffi_drain(listener.name, timeout)
}

fn listener_name(builder: Builder) -> Atom {
  case builder.name {
    Some(name) -> atom.create(name)
    None -> atom.create("roadrunner_gleam_" <> int.to_string(builder.port))
  }
}

fn listener_options(builder: Builder) -> Result(Dict(Atom, Dynamic), String) {
  use ip <- try_ip(builder.ip)
  use tls <- try_tls(builder)
  let ip = case ip {
    Some(ip) -> [#("ip", ip)]
    None -> []
  }
  let middlewares = case builder.compress {
    True -> [
      #("middlewares", dynamic.list([atom_dynamic("roadrunner_compress")])),
    ]
    False -> []
  }
  let tls = case tls {
    Some(tls) -> [#("tls", tls)]
    None -> []
  }
  let options =
    [
      #("port", dynamic.int(builder.port)),
      #(
        "protocols",
        dynamic.list(list.map(protocol_names(builder), atom_dynamic)),
      ),
      ..list.flatten([ip, tls, middlewares])
    ]
    |> list.map(fn(option) { #(atom.create(option.0), option.1) })
    |> dict.from_list
  let options = dict.merge(options, builder.options)
  let options = case builder.log_crash_values {
    True -> show_crash_values(options)
    False -> options
  }
  // The routes carry the handler, so an `option` never replaces them.
  Ok(dict.insert(options, atom.create("routes"), routes(builder.handler)))
}

fn try_ip(
  ip: Option(String),
  next: fn(Option(Dynamic)) -> Result(a, String),
) -> Result(a, String) {
  case ip {
    None -> next(None)
    Some(ip) ->
      case parse_ip(ip) {
        Ok(ip) -> next(Some(ip))
        Error(Nil) -> Error("invalid ip address: " <> ip)
      }
  }
}

fn try_tls(
  builder: Builder,
  next: fn(Option(Dynamic)) -> Result(a, String),
) -> Result(a, String) {
  case builder.tls, has_tls_option(builder) {
    None, _ -> next(None)
    Some(_), True -> Error("tls is set twice, with tls and with option")
    Some(tls), False ->
      case tls.to_options(tls) {
        Ok(options) -> next(Some(options))
        Error(reason) -> Error(reason)
      }
  }
}

fn protocol_names(builder: Builder) -> List(String) {
  let has_tls = option.is_some(builder.tls) || has_tls_option(builder)
  let tcp = case builder.protocols, has_tls {
    Some(Http1Only), _ | None, False -> ["http1"]
    Some(Http2Only), _ -> ["http2"]
    Some(Http1AndHttp2), _ | None, True -> ["http1", "http2"]
  }
  case option.map(builder.tls, tls.has_http3) {
    Some(True) -> list.append(tcp, ["http3"])
    Some(False) | None -> tcp
  }
}

fn has_tls_option(builder: Builder) -> Bool {
  dict.has_key(builder.options, atom.create("tls"))
}

fn atom_dynamic(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

@external(erlang, "roadrunner_gleam_ffi", "routes")
fn routes(handler: fn(Request) -> Response) -> Dynamic

@external(erlang, "roadrunner_gleam_ffi", "show_crash_values")
fn show_crash_values(options: Dict(Atom, Dynamic)) -> Dict(Atom, Dynamic)

@external(erlang, "roadrunner_gleam_ffi", "parse_ip")
fn parse_ip(ip: String) -> Result(Dynamic, Nil)

@external(erlang, "roadrunner_gleam_ffi", "start_link")
fn start_link(name: Atom, options: Dict(Atom, Dynamic)) -> Result(Pid, String)

@external(erlang, "roadrunner_gleam_ffi", "listener_port")
fn ffi_listener_port(name: Atom) -> Int

@external(erlang, "roadrunner_gleam_ffi", "stop")
fn ffi_stop(name: Atom) -> Nil

@external(erlang, "roadrunner_gleam_ffi", "drain")
fn ffi_drain(name: Atom, timeout: Int) -> Result(Nil, Int)

@external(erlang, "roadrunner_gleam_ffi", "listener_quic_port")
fn ffi_listener_quic_port(name: Atom) -> Result(Int, Nil)
