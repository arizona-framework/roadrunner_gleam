//// TLS for a listener: the certificate it serves, whether it serves HTTP/3
//// too, and whether it asks clients for a certificate. HTTP/3 always runs
//// over TLS, so it is set here and cannot be asked for without a
//// certificate.
////
//// ```gleam
//// import roadrunner_gleam
//// import roadrunner_gleam/tls
////
//// roadrunner_gleam.new(handle)
//// |> roadrunner_gleam.port(8443)
//// |> roadrunner_gleam.tls(
////   tls.new(certfile: "cert.pem", keyfile: "key.pem") |> tls.http3,
//// )
//// |> roadrunner_gleam.start
//// ```

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}

/// How to serve TLS, built with `new` and the functions that follow it and
/// given to `roadrunner_gleam.tls`.
pub opaque type Tls {
  Tls(
    certfile: String,
    keyfile: String,
    password: Option(Password),
    http3: Bool,
    client_certificate: Option(#(ClientCertificate, String)),
  )
}

/// Kept in a function, which prints without what it returns.
type Password =
  fn() -> Dynamic

/// What becomes of a client that sends no certificate when asked for one.
pub type ClientCertificate {
  /// It is served, and `request.peer_certificate` fails.
  Optional
  /// It is refused, before any request reaches the handler.
  Required
}

/// Serve the certificate and key in these PEM files.
pub fn new(certfile certfile: String, keyfile keyfile: String) -> Tls {
  Tls(
    certfile:,
    keyfile:,
    password: None,
    http3: False,
    client_certificate: None,
  )
}

/// The password of an encrypted key. With a wrong one, or without one, `start`
/// returns an error that names the file, and so it does for a key whose
/// encryption Erlang doesn't know. With a key from a named pipe, Erlang/OTP 27
/// finds that out only when a client connects. Printing the `Tls` value
/// doesn't show the password, and neither do errors and crash reports.
pub fn password(tls: Tls, password: String) -> Tls {
  Tls(..tls, password: Some(hidden_password(password)))
}

/// Also serve HTTP/3, over QUIC. With a fixed port, HTTP/3 is on the UDP
/// port with the same number; with port `0` it gets a UDP port of its own:
/// read it with `roadrunner_gleam.listener_quic_port`. The TCP protocols are
/// always served beside it, as clients learn of HTTP/3 from their responses.
pub fn http3(tls: Tls) -> Tls {
  Tls(..tls, http3: True)
}

/// Ask clients for a certificate that leads to one of the root certificate
/// authorities in the PEM file `cacertfile`, directly or through
/// intermediates, and read it with `request.peer_certificate`. An
/// intermediate in the file counts only with its root there too. A client
/// that sends any other certificate is refused, `Optional` or `Required`.
/// Erlang caches the file, so a new one in its place can take a few minutes
/// to be used.
///
/// HTTP/3 cannot ask for certificates. With `Optional`, its requests never
/// have one, even from a client that sent one before: clients move to HTTP/3
/// by themselves after a first response, so leave `http3` out when handlers
/// need the certificate. With `Required`, a listener that also has `http3`
/// returns an error from `start`.
pub fn client_certificate(
  tls: Tls,
  client_certificate: ClientCertificate,
  cacertfile cacertfile: String,
) -> Tls {
  Tls(..tls, client_certificate: Some(#(client_certificate, cacertfile)))
}

@internal
pub fn has_http3(tls: Tls) -> Bool {
  tls.http3
}

/// The `ssl` options for the listener. `ssl` on Erlang/OTP 27 decodes the key
/// only when a client connects, so its password is tried here.
@internal
pub fn to_options(tls: Tls) -> Result(Dynamic, String) {
  case tls.client_certificate, tls.http3 {
    Some(#(Required, _)), True ->
      Error("http3 cannot require client certificates")
    client_certificate, _ ->
      case check_password(tls.keyfile, tls.password) {
        Ok(Nil) ->
          [
            #("certfile", dynamic.string(tls.certfile)),
            #("keyfile", dynamic.string(tls.keyfile)),
            ..list.append(
              password_options(tls.password),
              client_certificate_options(client_certificate),
            )
          ]
          |> list.map(fn(option) { tuple2(atom_dynamic(option.0), option.1) })
          |> dynamic.list
          |> Ok
        Error(reason) -> Error(tls.keyfile <> ": " <> reason)
      }
  }
}

fn password_options(password: Option(Password)) -> List(#(String, Dynamic)) {
  case password {
    None -> []
    Some(password) -> [#("password", function_dynamic(password))]
  }
}

fn client_certificate_options(
  client_certificate: Option(#(ClientCertificate, String)),
) -> List(#(String, Dynamic)) {
  case client_certificate {
    None -> []
    Some(#(client_certificate, cacertfile)) -> [
      #("verify", atom_dynamic("verify_peer")),
      #("fail_if_no_peer_cert", dynamic.bool(client_certificate == Required)),
      #("cacertfile", dynamic.string(cacertfile)),
    ]
  }
}

fn atom_dynamic(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

@external(erlang, "roadrunner_gleam_ffi", "tuple2")
fn tuple2(a: Dynamic, b: Dynamic) -> Dynamic

@external(erlang, "roadrunner_gleam_ffi", "hidden_password")
fn hidden_password(password: String) -> Password

@external(erlang, "roadrunner_gleam_ffi", "check_password")
fn check_password(
  keyfile: String,
  password: Option(Password),
) -> Result(Nil, String)

@external(erlang, "roadrunner_gleam_ffi", "identity")
fn function_dynamic(password: Password) -> Dynamic
