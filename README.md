# roadrunner_gleam

[![CI](https://github.com/arizona-framework/roadrunner_gleam/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/arizona-framework/roadrunner_gleam/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/roadrunner_gleam.svg)](https://hex.pm/packages/roadrunner_gleam)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/roadrunner_gleam/)
[![License](https://img.shields.io/hexpm/l/roadrunner_gleam.svg)](https://github.com/arizona-framework/roadrunner_gleam/blob/main/LICENSE.md)

Run [Gleam](https://gleam.run) web apps on
[Roadrunner](https://github.com/arizona-framework/roadrunner), the
pure-Erlang HTTP/1.1, HTTP/2, HTTP/3 and WebSocket server.

## Requirements

Requires **OTP 27+** and **Gleam 1.19+**, with `rebar3` installed to build
Roadrunner.

## 🚧 Status

roadrunner_gleam is in `0.x`. The core is functional and covered by tests,
but the API may change between minor versions. Pin an exact version in your
deps if you need stability across upgrades.

## Installation

```sh
gleam add roadrunner_gleam
```

## Usage

```gleam
import gleam/erlang/process
import roadrunner_gleam
import roadrunner_gleam/request.{type Request}
import roadrunner_gleam/response.{type Response}

pub fn main() {
  let assert Ok(_) =
    roadrunner_gleam.new(handle)
    |> roadrunner_gleam.port(8080)
    |> roadrunner_gleam.start
  process.sleep_forever()
}

fn handle(request: Request) -> Response {
  case request.path_segments(request) {
    [] -> response.text("hello, roadrunner!")
    ["hello", name] -> response.text("hello, " <> name <> "!")
    _ -> response.new(404)
  }
}
```

```
$ curl localhost:8080/hello/gleam
hello, gleam!
```

To run the listener under a `gleam/otp` supervisor, add
`roadrunner_gleam.supervised(builder)` as a child.

## TLS, HTTP/2 and HTTP/3

```gleam
import roadrunner_gleam
import roadrunner_gleam/tls

roadrunner_gleam.new(handle)
|> roadrunner_gleam.port(8443)
|> roadrunner_gleam.tls(
  tls.new(certfile: "cert.pem", keyfile: "key.pem") |> tls.http3,
)
|> roadrunner_gleam.start
```

The module `roadrunner_gleam/tls` builds the settings, and
`roadrunner_gleam.tls` gives them to the listener. A TLS listener serves
HTTP/1.1 and HTTP/2 on the TCP port. `tls.http3` also serves HTTP/3 over QUIC
on the UDP port with the same number, or, with port `0`, on a UDP port of its
own that `listener_quic_port` returns.

`roadrunner_gleam.protocols` picks the TCP protocols, such as HTTP/2 without
TLS beside HTTP/1.1:

```gleam
|> roadrunner_gleam.protocols(roadrunner_gleam.Http1AndHttp2)
```

`tls.client_certificate` asks clients for a certificate, which
`request.peer_certificate` returns:

```gleam
tls.new(certfile: "cert.pem", keyfile: "key.pem")
|> tls.client_certificate(tls.Required, cacertfile: "clients.pem")
```

HTTP/3 cannot ask for certificates, so leave `tls.http3` out when you need
them.

A key encrypted with a password takes `tls.password`:

```gleam
tls.new(certfile: "cert.pem", keyfile: "key.pem")
|> tls.password(password)
```

## Limits and timeouts

```gleam
roadrunner_gleam.new(handle)
|> roadrunner_gleam.max_content_length(1_000_000)
|> roadrunner_gleam.max_clients(5000)
|> roadrunner_gleam.max_concurrent_requests(1000)
|> roadrunner_gleam.request_timeout(10_000)
|> roadrunner_gleam.keep_alive_timeout(30_000)
|> roadrunner_gleam.start
```

Any other Roadrunner listener option, such as `send_timeout` or
`rate_limit`, can be set with `roadrunner_gleam.option`.

While developing, `roadrunner_gleam.log_crash_values` shows the values in the
log of a crash, which are hidden by default.

## What works

- Handlers are plain Gleam functions, the same on HTTP/1.1, HTTP/2 and
  HTTP/3
- Requests are read in place, at the same cost as an Erlang handler
- Request bodies read before the handler, or on demand in pieces so large
  uploads never sit in memory whole
- Responses: complete, chunked and files, which never sit in memory whole
- `content-length` set for you on complete and file responses
- Response compression with `gzip` or `deflate` (`roadrunner_gleam.compress`)
- A heap floor, on by default: a connection keeps the heap its last
  request needed, so handlers that build sizeable responses, such as JSON,
  collect far less, and a WebSocket session does the same for the pushes
  it builds (`roadrunner_gleam.heap_floor`, `websocket.heap_floor`)
- Cookies, the client's address, the connection's peer and local address,
  and the client's TLS certificate
- `request.from_http` to test handlers without starting a listener
- WebSocket sessions over HTTP/1.1, with typed state, a `Subject` other
  processes can push through, and a `Selector` for anything else, such as
  monitors
- Responses that stay open and push data as messages arrive, such as
  server-sent events with a builder for them, on HTTP/1.1, HTTP/2 and
  HTTP/3
- Responses are `gleam_http` responses, so `gleam/http/response`'s
  `set_header`, `set_cookie`, `redirect` and the rest work on them, and
  `request.to_http` gives a `gleam_http` request
- Start, stop and drain listeners, or run them under a `gleam/otp`
  supervisor

## Sponsors

roadrunner_gleam is open source and maintained on personal time. If you or your company find it useful,
consider [sponsoring](https://github.com/sponsors/williamthome).

I also accept coffees ☕

[!["Buy Me A Coffee"](https://www.buymeacoffee.com/assets/img/custom_images/orange_img.png)](https://www.buymeacoffee.com/williamthome)

<a href="https://github.com/sponsors/williamthome">
  <img
    src="https://raw.githubusercontent.com/williamthome/williamthome/sponsorkit/sponsors.svg"
    alt="Sponsors"
  />
</a>

## License

Copyright (c) 2026 [William Fank Thomé](https://github.com/williamthome)

roadrunner_gleam is open-source under the Apache 2.0 License on
[GitHub](https://github.com/arizona-framework/roadrunner_gleam).

See [LICENSE.md](https://github.com/arizona-framework/roadrunner_gleam/blob/main/LICENSE.md) for more information.
