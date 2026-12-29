//// Which protocols a listener serves, with and without TLS, and client
//// certificates.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string
import roadrunner_gleam.{type Builder}
import roadrunner_gleam/request.{type Request}
import roadrunner_gleam/response.{type Response}
import roadrunner_gleam/tls.{type Tls}

// --- helpers --------------------------------------------------------

/// Answers with the request's HTTP version and whether it came with a
/// client certificate.
fn handler(request: Request) -> Response {
  let certificate = case request.peer_certificate(request) {
    Ok(_) -> " certificate"
    Error(Nil) -> ""
  }
  response.text(string.inspect(request.http_version(request)) <> certificate)
}

fn builder(name: String) -> Builder {
  roadrunner_gleam.new(handler)
  |> roadrunner_gleam.port(0)
  |> roadrunner_gleam.bind("127.0.0.1")
  |> roadrunner_gleam.name(name)
}

/// Starts the listener and hands the test its TCP port, and its UDP port
/// when it serves HTTP/3.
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

fn server_tls(name: String) -> Tls {
  let certs = certs(name)
  tls.new(certfile: certs.certfile, keyfile: certs.keyfile)
}

/// The response to a GET, or curl's exit status when the listener refuses it:
/// 22 when it says so with an HTTP error.
fn get(scheme: String, port: Int, args: List(String)) -> Result(String, Int) {
  let url = scheme <> "://127.0.0.1:" <> int.to_string(port)
  case try_curl(list.append(["-s", "-k", "--fail", ..args], [url])) {
    Ok(body) -> {
      let assert Ok(body) = bit_array.to_string(body)
      Ok(body)
    }
    Error(status) -> Error(status)
  }
}

fn get_h3(port: Int) -> String {
  let assert Ok(body) = bit_array.to_string(h3_request(port, "/", "GET", <<>>))
  body
}

/// PEM files: the server's certificate and key, the authority that signs
/// clients, and a client's certificate and key.
type Certs {
  Certs(
    certfile: String,
    keyfile: String,
    cacertfile: String,
    client_certfile: String,
    client_keyfile: String,
  )
}

fn certs(name: String) -> Certs {
  let #(certfile, keyfile, cacertfile, client_certfile, client_keyfile) =
    write_client_certs("build/test_client_certs/" <> name)
  Certs(certfile:, keyfile:, cacertfile:, client_certfile:, client_keyfile:)
}

@external(erlang, "roadrunner_gleam_test_ffi", "write_client_certs")
fn write_client_certs(dir: String) -> #(String, String, String, String, String)

@external(erlang, "roadrunner_gleam_test_ffi", "try_curl")
fn try_curl(args: List(String)) -> Result(BitArray, Int)

@external(erlang, "roadrunner_gleam_test_ffi", "h3_request")
fn h3_request(
  port: Int,
  path: String,
  method: String,
  body: BitArray,
) -> BitArray

// --- without TLS ----------------------------------------------------

const h1 = ["--http1.1"]

const h2 = ["--http2"]

const h2c = ["--http2-prior-knowledge"]

// HTTP/1.1 from a TLS client that doesn't say which protocols it speaks.
const no_alpn = ["--http1.1", "--no-alpn"]

pub fn plain_defaults_to_http1_test() {
  use port, quic_port <- serve(builder("rg_plain"))
  assert get("http", port, h1) == Ok("Http11")
  let assert Error(_) = get("http", port, h2c)
  assert quic_port == Error(Nil)
}

pub fn plain_http1_only_test() {
  use port, _ <- serve(
    builder("rg_plain_h1")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1Only),
  )
  assert get("http", port, h1) == Ok("Http11")
  let assert Error(_) = get("http", port, h2c)
}

pub fn plain_http2_only_test() {
  use port, _ <- serve(
    builder("rg_plain_h2")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http2Only),
  )
  assert get("http", port, h2c) == Ok("Http2")
  let assert Error(_) = get("http", port, h1)
}

pub fn plain_http1_and_http2_test() {
  use port, _ <- serve(
    builder("rg_plain_both")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1AndHttp2),
  )
  assert get("http", port, h1) == Ok("Http11")
  assert get("http", port, h2c) == Ok("Http2")
}

// --- with TLS -------------------------------------------------------

pub fn tls_defaults_to_http1_and_http2_test() {
  use port, quic_port <- serve(
    builder("rg_tls_default")
    |> roadrunner_gleam.tls(server_tls("rg_tls_default")),
  )
  assert get("https", port, h1) == Ok("Http11")
  assert get("https", port, no_alpn) == Ok("Http11")
  assert get("https", port, h2) == Ok("Http2")
  assert quic_port == Error(Nil)
}

// curl's `--http2` offers both, so the listener picks HTTP/1.1 here.
pub fn tls_http1_only_test() {
  use port, _ <- serve(
    builder("rg_tls_h1")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1Only)
    |> roadrunner_gleam.tls(server_tls("rg_tls_h1")),
  )
  assert get("https", port, h2) == Ok("Http11")
}

pub fn tls_http2_only_test() {
  use port, _ <- serve(
    builder("rg_tls_h2")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http2Only)
    |> roadrunner_gleam.tls(server_tls("rg_tls_h2")),
  )
  assert get("https", port, h2) == Ok("Http2")
  let assert Error(_) = get("https", port, h1)
  let assert Error(_) = get("https", port, no_alpn)
}

pub fn tls_http1_and_http2_test() {
  use port, _ <- serve(
    builder("rg_tls_both")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1AndHttp2)
    |> roadrunner_gleam.tls(server_tls("rg_tls_both")),
  )
  assert get("https", port, h1) == Ok("Http11")
  assert get("https", port, h2) == Ok("Http2")
}

pub fn http3_beside_the_default_protocols_test() {
  use port, quic_port <- serve(
    builder("rg_h3_default")
    |> roadrunner_gleam.tls(server_tls("rg_h3_default") |> tls.http3),
  )
  let assert Ok(quic_port) = quic_port
  assert get("https", port, h1) == Ok("Http11")
  assert get("https", port, h2) == Ok("Http2")
  assert get_h3(quic_port) == "Http3"
}

pub fn http3_beside_http1_only_test() {
  use port, quic_port <- serve(
    builder("rg_h3_h1")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1Only)
    |> roadrunner_gleam.tls(server_tls("rg_h3_h1") |> tls.http3),
  )
  let assert Ok(quic_port) = quic_port
  assert get("https", port, h2) == Ok("Http11")
  assert get_h3(quic_port) == "Http3"
}

pub fn http3_beside_http2_only_test() {
  use port, quic_port <- serve(
    builder("rg_h3_h2")
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http2Only)
    |> roadrunner_gleam.tls(server_tls("rg_h3_h2") |> tls.http3),
  )
  let assert Ok(quic_port) = quic_port
  assert get("https", port, h2) == Ok("Http2")
  let assert Error(_) = get("https", port, h1)
  assert get("https", port, no_alpn) == Error(22)
  assert get_h3(quic_port) == "Http3"
}

// A guard on the types: with and without TLS a builder is a `Builder`, so
// TLS can come from an app's configuration.
pub fn tls_from_configuration_test() {
  let configure = fn(builder: Builder, tls: Option(Tls)) -> Builder {
    case tls {
      Some(tls) -> roadrunner_gleam.tls(builder, tls)
      None -> builder
    }
  }
  {
    use port, _ <- serve(configure(builder("rg_config_plain"), None))
    assert get("http", port, h1) == Ok("Http11")
  }
  use port, _ <- serve(configure(
    builder("rg_config_tls"),
    Some(server_tls("rg_config_tls")),
  ))
  assert get("https", port, h1) == Ok("Http11")
}

// --- client certificates --------------------------------------------

fn client_args(certs: Certs) -> List(String) {
  ["--cert", certs.client_certfile, "--key", certs.client_keyfile]
}

// The server's own certificate is not signed by the clients' authority.
fn untrusted_args(certs: Certs) -> List(String) {
  ["--cert", certs.certfile, "--key", certs.keyfile]
}

fn client_certificate_builder(
  name: String,
  certs: Certs,
  client_certificate: tls.ClientCertificate,
) -> Builder {
  builder(name)
  |> roadrunner_gleam.tls(
    tls.new(certfile: certs.certfile, keyfile: certs.keyfile)
    |> tls.client_certificate(client_certificate, cacertfile: certs.cacertfile),
  )
}

pub fn client_certificate_not_asked_for_test() {
  let certs = certs("rg_cert_none")
  use port, _ <- serve(
    builder("rg_cert_none")
    |> roadrunner_gleam.tls(tls.new(
      certfile: certs.certfile,
      keyfile: certs.keyfile,
    )),
  )
  assert get("https", port, client_args(certs)) == Ok("Http2")
}

pub fn client_certificate_optional_test() {
  let certs = certs("rg_cert_optional")
  use port, _ <- serve(client_certificate_builder(
    "rg_cert_optional",
    certs,
    tls.Optional,
  ))
  assert get("https", port, []) == Ok("Http2")
  assert get("https", port, client_args(certs)) == Ok("Http2 certificate")
  let assert Error(_) = get("https", port, untrusted_args(certs))
}

pub fn client_certificate_required_test() {
  let certs = certs("rg_cert_required")
  use port, _ <- serve(client_certificate_builder(
    "rg_cert_required",
    certs,
    tls.Required,
  ))
  assert get("https", port, client_args(certs)) == Ok("Http2 certificate")
  assert get("https", port, list.append(h1, client_args(certs)))
    == Ok("Http11 certificate")
  let assert Error(_) = get("https", port, [])
  let assert Error(_) = get("https", port, h1)
  let assert Error(_) = get("https", port, untrusted_args(certs))
}

pub fn client_certificate_optional_with_http3_test() {
  let certs = certs("rg_cert_h3")
  use port, quic_port <- serve(
    builder("rg_cert_h3")
    |> roadrunner_gleam.tls(
      tls.new(certfile: certs.certfile, keyfile: certs.keyfile)
      |> tls.client_certificate(tls.Optional, cacertfile: certs.cacertfile)
      |> tls.http3,
    ),
  )
  let assert Ok(quic_port) = quic_port
  assert get("https", port, client_args(certs)) == Ok("Http2 certificate")
  assert get_h3(quic_port) == "Http3"
}

pub fn client_certificate_required_with_http3_test() {
  let certs = certs("rg_cert_h3_required")
  let assert Error(actor.InitFailed("http3 cannot require client certificates")) =
    builder("rg_cert_h3_required")
    |> roadrunner_gleam.tls(
      tls.new(certfile: certs.certfile, keyfile: certs.keyfile)
      |> tls.http3
      |> tls.client_certificate(tls.Required, cacertfile: certs.cacertfile),
    )
    |> roadrunner_gleam.start
}

// --- option ---------------------------------------------------------

const with_http3 = ["http1", "http2", "http3"]

fn protocols_option(names: List(String)) -> Dynamic {
  names
  |> list.map(fn(name) { atom.to_dynamic(atom.create(name)) })
  |> dynamic.list
}

pub fn protocols_option_overrides_test() {
  use port, quic_port <- serve(
    builder("rg_option_protocols")
    |> roadrunner_gleam.option("protocols", protocols_option(["http1"]))
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http2Only)
    |> roadrunner_gleam.tls(server_tls("rg_option_protocols") |> tls.http3),
  )
  assert get("https", port, h2) == Ok("Http11")
  assert quic_port == Error(Nil)
}

pub fn tls_option_alone_test() {
  let certs = certs("rg_option_tls")
  use port, quic_port <- serve(
    builder("rg_option_tls")
    |> roadrunner_gleam.option(
      "tls",
      server_options(certs.certfile, certs.keyfile),
    ),
  )
  assert get("https", port, h1) == Ok("Http11")
  assert get("https", port, h2) == Ok("Http2")
  assert quic_port == Error(Nil)
}

pub fn tls_option_with_protocols_test() {
  let certs = certs("rg_option_tls_h1")
  use port, _ <- serve(
    builder("rg_option_tls_h1")
    |> roadrunner_gleam.option(
      "tls",
      server_options(certs.certfile, certs.keyfile),
    )
    |> roadrunner_gleam.protocols(roadrunner_gleam.Http1Only),
  )
  assert get("https", port, h2) == Ok("Http11")
}

pub fn tls_option_with_http3_test() {
  let certs = certs("rg_option_tls_h3")
  use port, quic_port <- serve(
    builder("rg_option_tls_h3")
    |> roadrunner_gleam.option(
      "tls",
      server_options(certs.certfile, certs.keyfile),
    )
    |> roadrunner_gleam.option("protocols", protocols_option(with_http3)),
  )
  let assert Ok(quic_port) = quic_port
  assert get("https", port, h2) == Ok("Http2")
  assert get_h3(quic_port) == "Http3"
}

// The compiler refuses HTTP/3 without TLS on the builder. Through `option`,
// which takes anything, the start does.
pub fn http3_option_needs_tls_test() {
  let assert Error(actor.InitFailed(reason)) =
    builder("rg_option_h3_plain")
    |> roadrunner_gleam.option("protocols", protocols_option(with_http3))
    |> roadrunner_gleam.start
  assert string.contains(reason, "http3_requires_tls")
}

// The option replaces every TLS setting, so it would drop the certificate
// asked of clients: refused, whichever comes last.
pub fn tls_option_beside_tls_test() {
  let certs = certs("rg_option_tls_twice")
  let options = server_options(certs.certfile, certs.keyfile)
  let required =
    tls.new(certfile: certs.certfile, keyfile: certs.keyfile)
    |> tls.client_certificate(tls.Required, cacertfile: certs.cacertfile)
  let assert Error(actor.InitFailed(
    "tls is set twice, with tls and with option",
  )) =
    builder("rg_option_tls_last")
    |> roadrunner_gleam.tls(required)
    |> roadrunner_gleam.option("tls", options)
    |> roadrunner_gleam.start
  let assert Error(actor.InitFailed(
    "tls is set twice, with tls and with option",
  )) =
    builder("rg_option_tls_first")
    |> roadrunner_gleam.option("tls", options)
    |> roadrunner_gleam.tls(required)
    |> roadrunner_gleam.start
}

@external(erlang, "roadrunner_gleam_test_ffi", "server_options")
fn server_options(certfile: String, keyfile: String) -> Dynamic
