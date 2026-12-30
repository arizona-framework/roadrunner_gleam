//// The functions for limits, timeouts, the log of a crash and the password of
//// a key: that each does what it says, with the listener running.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/string
import roadrunner_gleam.{type Builder}
import roadrunner_gleam/request.{type Request}
import roadrunner_gleam/response.{type Response}
import roadrunner_gleam/tls.{type Tls}

// --- helpers --------------------------------------------------------

fn handler(request: Request) -> Response {
  case request.path(request) {
    "/body" -> response.text(string.inspect(request.read_body(request)))
    "/slow" -> {
      process.sleep(700)
      response.text("slow")
    }
    "/hold" -> {
      hold()
      response.text("held")
    }
    "/crash" -> {
      let assert Ok(text) = lookup(request)
      response.text(text)
    }
    _ -> response.text("hello")
  }
}

/// An error the compiler doesn't see coming.
fn lookup(request: Request) -> Result(String, String) {
  case request.path(request) {
    "/crash" -> Error("hidden-value")
    path -> Ok(path)
  }
}

fn builder(name: String) -> Builder {
  roadrunner_gleam.new(handler)
  |> roadrunner_gleam.port(0)
  |> roadrunner_gleam.bind("127.0.0.1")
  |> roadrunner_gleam.name(name)
  |> roadrunner_gleam.protocols(roadrunner_gleam.Http1AndHttp2)
}

fn serve(builder: Builder, test_body: fn(Int, Result(Int, Nil)) -> a) -> a {
  let assert Ok(actor.Started(data: listener, ..)) =
    roadrunner_gleam.start(builder)
  let result =
    test_body(
      roadrunner_gleam.listener_port(listener),
      roadrunner_gleam.listener_quic_port(listener),
    )
  roadrunner_gleam.stop(listener)
  result
}

fn post(path: String, sent: String) -> String {
  "POST "
  <> path
  <> " HTTP/1.1\r\nhost: localhost\r\ncontent-length: 100\r\nconnection: close\r\n\r\n"
  <> sent
}

/// An HTTP/2 connection without TLS that has sent its preface and settings.
const h2_preface = <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n":utf8, 0:24, 4, 0, 0:32>>

/// The headers of a `POST /body` on stream 1, its body still to come.
const h2_post = <<
  18:24, 1, 4, 1:32, 0x83, 0x86, 0x04, 5, "/body":utf8, 0x01, 7, "a.local":utf8,
>>

fn contains(data: BitArray, text: String) -> Bool {
  contains_bits(data, <<text:utf8>>)
}

fn curl_text(args: List(String)) -> String {
  let assert Ok(text) = bit_array.to_string(curl(["-s", "-k", ..args]))
  text
}

fn url(scheme: String, port: Int, path: String) -> String {
  scheme <> "://127.0.0.1:" <> int.to_string(port) <> path
}

@external(erlang, "roadrunner_gleam_test_ffi", "curl")
fn curl(args: List(String)) -> BitArray

@external(erlang, "roadrunner_gleam_test_ffi", "h3_request")
fn h3_request(
  port: Int,
  path: String,
  method: String,
  body: BitArray,
) -> BitArray

@external(erlang, "roadrunner_gleam_test_ffi", "contains")
fn contains_bits(data: BitArray, part: BitArray) -> Bool

@external(erlang, "roadrunner_gleam_test_ffi", "until_closed")
fn until_closed(port: Int, bytes: BitArray) -> #(BitArray, Int)

@external(erlang, "roadrunner_gleam_test_ffi", "open_get")
fn open_get(port: Int, path: String) -> Socket

@external(erlang, "roadrunner_gleam_test_ffi", "ws_close")
fn close(socket: Socket) -> Nil

type Socket

@external(erlang, "roadrunner_gleam_test_ffi", "throttled")
fn throttled(listener: String, hold: fn() -> a, request: fn() -> b) -> Bool

@external(erlang, "roadrunner_gleam_test_ffi", "hold")
fn hold() -> Nil

@external(erlang, "roadrunner_gleam_test_ffi", "capture_log")
fn capture_log(run: fn() -> a) -> #(String, List(String))

// --- limits ---------------------------------------------------------

const body_of_5 = ["--data-binary", "12345"]

pub fn max_content_length_test() {
  use port, _ <- serve(
    builder("rg_max_content") |> roadrunner_gleam.max_content_length(4),
  )
  let status = fn(protocol) {
    curl_text(
      list.flatten([
        ["-o", "/dev/null", "-w", "%{http_code}", protocol],
        body_of_5,
        [url("http", port, "/")],
      ]),
    )
  }
  assert status("--http1.1") == "413"
  assert status("--http2-prior-knowledge") == "413"
}

pub fn max_content_length_on_demand_test() {
  use port, _ <- serve(
    builder("rg_max_content_demand")
    |> roadrunner_gleam.max_content_length(4)
    |> roadrunner_gleam.read_body_on_demand,
  )
  let read = fn(protocol) {
    curl_text(
      list.flatten([[protocol], body_of_5, [url("http", port, "/body")]]),
    )
  }
  assert read("--http1.1") == "Error(BodyTooLarge)"
  assert read("--http2-prior-knowledge") == "Error(BodyTooLarge)"
}

pub fn max_clients_test() {
  use port, _ <- serve(
    builder("rg_max_clients") |> roadrunner_gleam.max_clients(1),
  )
  let first = open_get(port, "/")
  let #(answer, _) = until_closed(port, <<>>)
  assert answer == <<>>
  close(first)
}

pub fn max_concurrent_requests_http2_test() {
  use port, _ <- serve(
    builder("rg_max_requests_h2") |> roadrunner_gleam.max_concurrent_requests(1),
  )
  let get = fn(path) {
    curl(["-s", "--http2-prior-knowledge", url("http", port, path)])
  }
  assert throttled("rg_max_requests_h2", fn() { get("/hold") }, fn() {
    get("/")
  })
}

// The limit counts both protocols, so HTTP/2 holds the one request there may be:
// a second client of HTTP/3, in Docker on CI, could start too late.
pub fn max_concurrent_requests_http3_test() {
  let #(certfile, keyfile) = write_cert("build/test_options/max_requests_h3")
  use port, quic_port <- serve(
    builder("rg_max_requests_h3")
    |> roadrunner_gleam.tls(tls.new(certfile:, keyfile:) |> tls.http3)
    |> roadrunner_gleam.max_concurrent_requests(1),
  )
  let assert Ok(quic_port) = quic_port
  assert throttled(
    "rg_max_requests_h3",
    fn() { curl(["-s", "-k", "--http2", url("https", port, "/hold")]) },
    fn() { h3_request(quic_port, "/", "GET", <<>>) },
  )
}

@external(erlang, "roadrunner_gleam_test_ffi", "write_cert")
fn write_cert(dir: String) -> #(String, String)

// --- timeouts -------------------------------------------------------

pub fn request_timeout_test() {
  use port, _ <- serve(
    builder("rg_request_timeout") |> roadrunner_gleam.request_timeout(300),
  )
  let #(answer, waited) =
    until_closed(port, <<"GET / HTTP/1.1\r\nhost: localhost\r\n":utf8>>)
  assert contains(answer, "HTTP/1.1 408")
  assert waited >= 300 && waited < 5000
}

pub fn request_timeout_leaves_the_handler_test() {
  use port, _ <- serve(
    builder("rg_request_timeout_handler")
    |> roadrunner_gleam.request_timeout(300),
  )
  assert curl_text(["--http1.1", url("http", port, "/slow")]) == "slow"
  assert curl_text(["--http2-prior-knowledge", url("http", port, "/slow")])
    == "slow"
}

pub fn request_timeout_of_a_body_on_demand_test() {
  use port, _ <- serve(
    builder("rg_request_timeout_body")
    |> roadrunner_gleam.request_timeout(300)
    |> roadrunner_gleam.keep_alive_timeout(1000)
    |> roadrunner_gleam.read_body_on_demand,
  )
  let timed_out = "ReadFailed(\"request_timeout\")"
  let #(answer, _) = until_closed(port, <<post("/body", "abc"):utf8>>)
  assert contains(answer, timed_out)
  let #(answer, _) = until_closed(port, <<h2_preface:bits, h2_post:bits>>)
  assert contains(answer, timed_out)
}

pub fn keep_alive_timeout_test() {
  use port, _ <- serve(
    builder("rg_keep_alive") |> roadrunner_gleam.keep_alive_timeout(1000),
  )
  let #(answer, waited) =
    until_closed(port, <<"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n":utf8>>)
  assert contains(answer, "hello")
  assert waited >= 1000 && waited < 10_000
  // An HTTP/2 connection that never sends a request.
  let #(_, waited) = until_closed(port, h2_preface)
  assert waited >= 1000 && waited < 10_000
}

pub fn a_wrong_number_is_an_error_test() {
  let refused = fn(set: fn(Builder, Int) -> Builder) {
    let assert Error(actor.InitFailed(_)) =
      builder("rg_wrong_number") |> set(-1) |> roadrunner_gleam.start
    Nil
  }
  refused(roadrunner_gleam.max_content_length)
  refused(roadrunner_gleam.max_clients)
  refused(roadrunner_gleam.max_concurrent_requests)
  refused(roadrunner_gleam.request_timeout)
  refused(roadrunner_gleam.keep_alive_timeout)
}

pub fn the_last_call_wins_test() {
  let status = fn(builder) {
    use port, _ <- serve(builder)
    curl_text(
      list.flatten([
        ["-o", "/dev/null", "-w", "%{http_code}"],
        body_of_5,
        [url("http", port, "/")],
      ]),
    )
  }
  assert status(
      builder("rg_last_option")
      |> roadrunner_gleam.max_content_length(100)
      |> roadrunner_gleam.option("max_content_length", dynamic.int(4)),
    )
    == "413"
  assert status(
      builder("rg_last_function")
      |> roadrunner_gleam.option("max_content_length", dynamic.int(4))
      |> roadrunner_gleam.max_content_length(100),
    )
    == "200"
}

// --- the log of a crash ---------------------------------------------

/// The log of a crash, and the queries in its metadata.
fn crash_log(builder: Builder) -> #(String, List(String)) {
  use port, _ <- serve(builder)
  use <- capture_log
  curl(["-s", url("http", port, "/crash?q=1")])
}

fn log_option(name: String, value: Bool) -> Dynamic {
  dynamic.properties([
    #(atom.to_dynamic(atom.create(name)), dynamic.bool(value)),
  ])
}

pub fn crash_values_are_hidden_test() {
  let #(text, _) = crash_log(builder("rg_log_default"))
  assert string.contains(text, "redacted")
  assert !string.contains(text, "hidden-value")
}

pub fn log_crash_values_test() {
  let #(text, queries) =
    crash_log(builder("rg_log_values") |> roadrunner_gleam.log_crash_values)
  assert string.contains(text, "hidden-value")
  assert queries == []
}

pub fn log_crash_values_with_the_log_option_test() {
  let query = log_option("query", True)
  let #(text, queries) =
    crash_log(
      builder("rg_log_values_first")
      |> roadrunner_gleam.log_crash_values
      |> roadrunner_gleam.option("log", query),
    )
  assert string.contains(text, "hidden-value")
  assert list.contains(queries, "q=1")
  let #(text, queries) =
    crash_log(
      builder("rg_log_values_last")
      |> roadrunner_gleam.option("log", query)
      |> roadrunner_gleam.log_crash_values,
    )
  assert string.contains(text, "hidden-value")
  assert list.contains(queries, "q=1")
}

pub fn redact_set_with_option_wins_test() {
  let #(text, _) =
    crash_log(
      builder("rg_log_redact")
      |> roadrunner_gleam.option("log", log_option("redact", True))
      |> roadrunner_gleam.log_crash_values,
    )
  assert !string.contains(text, "hidden-value")
}

pub fn a_log_option_that_is_no_map_is_an_error_test() {
  let assert Error(actor.InitFailed(_)) =
    builder("rg_log_no_map")
    |> roadrunner_gleam.option("log", dynamic.int(1))
    |> roadrunner_gleam.log_crash_values
    |> roadrunner_gleam.start
}

// --- the password of a key ------------------------------------------

type KeyKind {
  Pkcs8
  Unsupported
  Traditional
  Secp256k1
}

@external(erlang, "roadrunner_gleam_test_ffi", "write_encrypted_cert")
fn write_encrypted_cert(
  dir: String,
  kind: KeyKind,
  password: String,
) -> #(String, String)

/// A listener's certificate, its key encrypted with this password. `ssl`
/// caches PEM files by path, so each listener has a directory of its own.
fn encrypted_tls(name: String, kind: KeyKind, password: String) -> Tls {
  let #(certfile, keyfile) =
    write_encrypted_cert("build/test_options/" <> name, kind, password)
  tls.new(certfile:, keyfile:)
}

fn serves_all_protocols(name: String, tls: Tls) -> Nil {
  use port, quic_port <- serve(
    builder(name) |> roadrunner_gleam.tls(tls |> tls.http3),
  )
  let assert Ok(quic_port) = quic_port
  assert curl_text(["--http1.1", url("https", port, "/")]) == "hello"
  assert curl_text(["--http2", url("https", port, "/")]) == "hello"
  assert h3_request(quic_port, "/", "GET", <<>>) == <<"hello":utf8>>
}

pub fn password_test() {
  encrypted_tls("rg_password", Pkcs8, "right-password")
  |> tls.password("right-password")
  |> serves_all_protocols("rg_password", _)
}

pub fn password_beyond_ascii_test() {
  encrypted_tls("rg_password_utf8", Pkcs8, "pässwörd-€")
  |> tls.password("pässwörd-€")
  |> serves_all_protocols("rg_password_utf8", _)
}

pub fn password_of_a_traditional_key_test() {
  encrypted_tls("rg_password_old", Traditional, "right-password")
  |> tls.password("right-password")
  |> serves_all_protocols("rg_password_old", _)
}

// HTTP/3 refuses this kind of key, `ssl` doesn't: the check of the password
// must not either.
pub fn password_of_a_key_that_http3_refuses_test() {
  let tls =
    encrypted_tls("rg_password_k1", Secp256k1, "right-password")
    |> tls.password("right-password")
  use port, _ <- serve(builder("rg_password_k1") |> roadrunner_gleam.tls(tls))
  assert curl_text([
      "--tls-max",
      "1.2",
      "--curves",
      "secp256k1:prime256v1",
      url("https", port, "/"),
    ])
    == "hello"
}

pub fn password_for_a_key_without_one_test() {
  let #(certfile, keyfile) = write_cert("build/test_options/no_password")
  tls.new(certfile:, keyfile:)
  |> tls.password("not needed")
  |> serves_all_protocols("rg_password_unused", _)
}

fn start_error(name: String, tls: Tls) -> String {
  let assert Error(actor.InitFailed(reason)) =
    builder(name) |> roadrunner_gleam.tls(tls) |> roadrunner_gleam.start
  reason
}

// Without the check in `start`, `ssl` on Erlang/OTP 27 would start, and refuse
// every client.
pub fn wrong_password_test() {
  let refused = fn(name, kind) {
    let tls =
      encrypted_tls(name, kind, "right-password")
      |> tls.password("wrong-password")
    let expected =
      "build/test_options/"
      <> name
      <> "/key.pem: the password is wrong, or the key is encrypted in a way that Erlang cannot decode"
    assert start_error(name, tls) == expected
    assert start_error(name, tls |> tls.http3) == expected
  }
  refused("rg_password_wrong", Pkcs8)
  refused("rg_password_wrong_old", Traditional)
}

// Erlang can't decode a key encrypted this way, whatever its password.
pub fn unsupported_encryption_test() {
  let tls = encrypted_tls("rg_password_3des", Unsupported, "right-password")
  let expected =
    "build/test_options/rg_password_3des/key.pem: the file is damaged, or the key is encrypted in a way that Erlang cannot decode"
  assert start_error("rg_password_3des", tls) == expected
  assert start_error("rg_password_3des", tls |> tls.password("right-password"))
    == expected
}

pub fn damaged_key_test() {
  let #(certfile, keyfile) = write_cert("build/test_options/damaged")
  cut_in_half(keyfile)
  let tls = tls.new(certfile:, keyfile:)
  assert start_error("rg_key_damaged", tls)
    == "build/test_options/damaged/key.pem: the file is damaged, or the key is encrypted in a way that Erlang cannot decode"
}

@external(erlang, "roadrunner_gleam_test_ffi", "cut_in_half")
fn cut_in_half(file: String) -> Nil

// A pipe gives the key once, to `ssl`, so the check must not read it.
pub fn key_from_a_pipe_test() {
  let #(certfile, keyfile) = write_cert("build/test_options/pipe")
  use pipe <- with_pipe(keyfile)
  let tls = tls.new(certfile:, keyfile: pipe)
  use port, _ <- serve(builder("rg_pipe") |> roadrunner_gleam.tls(tls))
  assert curl_text([url("https", port, "/")]) == "hello"
}

@external(erlang, "roadrunner_gleam_test_ffi", "with_pipe")
fn with_pipe(file: String, run: fn(String) -> a) -> a

pub fn missing_password_test() {
  let tls = encrypted_tls("rg_password_missing", Pkcs8, "right-password")
  let expected =
    "build/test_options/rg_password_missing/key.pem: the key needs a password"
  assert start_error("rg_password_missing", tls) == expected
  assert start_error("rg_password_missing", tls |> tls.http3) == expected
}

pub fn password_is_not_shown_test() {
  let tls =
    tls.new(certfile: "cert.pem", keyfile: "key.pem")
    |> tls.password("right-password")
  assert !string.contains(string.inspect(tls), "right-password")
}
