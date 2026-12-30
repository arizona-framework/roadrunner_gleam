-module(roadrunner_gleam_test_ffi).
-export([request/4, silence_logger/0, write_cert/1, tls_get/1, alpn/1]).
-export([ws_connect/2, ws_send/3, ws_recv/1, ws_close/1, open_get/2, raw_request/2]).
-export([unix_get/1, unix_address/1, curl/1, h3_request/4, ws_closed/1]).
-export([contains/2, until_closed/2, throttled/3, hold/0, with_pipe/2, cut_in_half/1, capture_log/1, log/2, write_encrypted_cert/3]).
-export([try_curl/1, write_client_certs/1, server_options/2]).
-export([min_heap_size/0, default_min_heap_size/0, rounded_heap_size/1, alloc/0]).

%% A test certificate chain and key written as PEM files under `Dir`.
write_cert(Dir) ->
    Key = fun() -> public_key:generate_key({namedCurve, secp256r1}) end,
    Chain = [{key, Key()}, {digest, sha256}],
    #{server_config := Config} = public_key:pkix_test_data(#{
        server_chain => #{root => Chain, peer => [{key, Key()}, {digest, sha256}]},
        client_chain => #{root => Chain, peer => [{key, Key()}, {digest, sha256}]}
    }),
    Cert = proplists:get_value(cert, Config),
    CaCerts = proplists:get_value(cacerts, Config),
    {KeyType, KeyDer} = proplists:get_value(key, Config),
    ok = filelib:ensure_path(Dir),
    CertFile = filename:join(Dir, ~"cert.pem"),
    KeyFile = filename:join(Dir, ~"key.pem"),
    ok = file:write_file(
        CertFile,
        public_key:pem_encode([{'Certificate', C, not_encrypted} || C <- [Cert | CaCerts]])
    ),
    ok = file:write_file(KeyFile, public_key:pem_encode([{KeyType, KeyDer, not_encrypted}])),
    {CertFile, KeyFile}.

%% PEM files under `Dir` for client certificates: the server's certificate and
%% key, the authority that signs clients, and a client's certificate and key.
%% `ssl` caches PEM files by path, so each listener needs a `Dir` of its own.
write_client_certs(Dir) ->
    Key = fun() -> [{key, public_key:generate_key({namedCurve, secp256r1})}, {digest, sha256}] end,
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => Key(), peer => Key()},
        client_chain => #{root => Key(), peer => Key()}
    }),
    ok = filelib:ensure_path(Dir),
    Write = fun(Name, Entries) ->
        File = filename:join(Dir, Name),
        ok = file:write_file(
            File, public_key:pem_encode([{Type, Der, not_encrypted} || {Type, Der} <- Entries])
        ),
        File
    end,
    Get = fun proplists:get_value/2,
    {
        Write(~"cert.pem", [{'Certificate', Get(cert, Server)}]),
        Write(~"key.pem", [Get(key, Server)]),
        Write(~"clients.pem", [
            {'Certificate', Ca}
         || Ca <- Get(cacerts, Server), public_key:pkix_is_issuer(Get(cert, Client), Ca)
        ]),
        Write(~"client.pem", [{'Certificate', Get(cert, Client)}]),
        Write(~"client_key.pem", [Get(key, Client)])
    }.

%% A certificate and its key, encrypted with `Password`, as PEM files under
%% `Dir`: the key as PKCS#8 or in the older, "traditional" way. `secp256k1` is
%% PKCS#8 with a key on that curve.
write_encrypted_cert(Dir, Kind, Password) ->
    ok = filelib:ensure_path(Dir),
    File = fun(Name) -> filename:join(Dir, Name) end,
    ok = file:write_file(File(~"password"), Password),
    Encrypt =
        case Kind of
            traditional -> [~"ec -aes256 -in ", File(~"plain.pem")];
            unsupported -> [~"pkcs8 -topk8 -v1 PBE-SHA1-3DES -in ", File(~"plain.pem")];
            _ -> [~"pkcs8 -topk8 -v2 aes-256-cbc -in ", File(~"plain.pem")]
        end,
    Curve =
        case Kind of
            secp256k1 -> ~"secp256k1";
            _ -> ~"prime256v1"
        end,
    ok = openssl([~"ecparam -genkey -name ", Curve, ~" -noout -out ", File(~"plain.pem")]),
    ok = openssl([Encrypt, ~" -out ", File(~"key.pem"), ~" -passout file:", File(~"password")]),
    ok = openssl([
        ~"req -x509 -new -subj /CN=localhost -days 2 -key ", File(~"plain.pem"),
        ~" -out ", File(~"cert.pem")
    ]),
    {File(~"cert.pem"), File(~"key.pem")}.

%% Cut a file in half, as a copy that broke off.
cut_in_half(File) ->
    {ok, Content} = file:read_file(File),
    ok = file:write_file(File, binary:part(Content, 0, byte_size(Content) div 2)),
    nil.

%% `Fun` with the path of a named pipe that gives the content of `File` once, to
%% its first reader. `timeout`, where there is one, ends a writer without any.
with_pipe(File, Fun) ->
    Pipe = <<File/binary, ".pipe">>,
    _ = file:delete(Pipe),
    "" = shell(["mkfifo ", Pipe]),
    Script = iolist_to_binary(["cat ", File, " > ", Pipe]),
    {Program, Args} =
        case os:find_executable("timeout") of
            false -> {"/bin/sh", [~"-c", Script]};
            Timeout -> {Timeout, [~"20", ~"sh", ~"-c", Script]}
        end,
    _ = open_port({spawn_executable, Program}, [{args, Args}]),
    try
        Fun(Pipe)
    after
        ok = file:delete(Pipe)
    end.

shell(Command) ->
    os:cmd(binary_to_list(iolist_to_binary(Command))).

openssl(Args) ->
    Command = binary_to_list(iolist_to_binary([~"openssl ", Args, ~" 2>&1 && echo done"])),
    Output = os:cmd(Command),
    case lists:suffix("done\n", Output) of
        true -> ok;
        false -> error({openssl_failed, Output})
    end.

%% The `ssl` options for a server's certificate, as `option` takes them.
server_options(CertFile, KeyFile) ->
    [{certfile, CertFile}, {keyfile, KeyFile}].

%% An HTTPS GET that skips certificate checks, returning the body.
tls_get(Url) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, {{_, 200, _}, _, Body}} =
        httpc:request(get, {binary_to_list(Url), []}, [{ssl, [{verify, verify_none}]}], [
            {body_format, binary}
        ]),
    Body.

%% The protocol the server picks when a client offers h2 and http/1.1.
alpn(Port) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, Socket} = ssl:connect("127.0.0.1", Port, [
        {verify, verify_none}, {alpn_advertised_protocols, [~"h2", ~"http/1.1"]}
    ]),
    {ok, Protocol} = ssl:negotiated_protocol(Socket),
    ok = ssl:close(Socket),
    Protocol.

silence_logger() ->
    _ = logger:remove_handler(default),
    nil.

%% A plain HTTP/1.1 request through `httpc`, returning
%% `{Status, Headers, Body}` with binary headers and body.
request(Method, Url, Headers, Body) ->
    {ok, _} = application:ensure_all_started(inets),
    HttpcHeaders = [{binary_to_list(N), binary_to_list(V)} || {N, V} <- Headers],
    Request =
        case Method of
            get -> {binary_to_list(Url), HttpcHeaders};
            _ -> {binary_to_list(Url), HttpcHeaders, "application/octet-stream", Body}
        end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} =
        httpc:request(Method, Request, [], [{body_format, binary}]),
    {Status, [{list_to_binary(N), list_to_binary(V)} || {N, V} <- RespHeaders], RespBody}.

%% A minimal WebSocket client over a passive socket, enough for small
%% frames: connect returns the socket and the 101 response headers.
ws_connect(Port, Path) ->
    {ok, Socket} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [
        ~"GET ", Path, ~" HTTP/1.1\r\n",
        ~"host: 127.0.0.1\r\n",
        ~"upgrade: websocket\r\n",
        ~"connection: Upgrade\r\n",
        ~"sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        ~"sec-websocket-version: 13\r\n\r\n"
    ]),
    {ok, Head, Rest} = recv_head(Socket, <<>>),
    %% Frames the server sent right after the 101 can come in the same
    %% read; keep them for `ws_recv/1`.
    _ = put({ws_buffer, Socket}, Rest),
    [StatusLine | Lines] = binary:split(Head, ~"\r\n", [global, trim_all]),
    <<"HTTP/1.1 101", _/binary>> = StatusLine,
    Headers = [
        {roadrunner_bin:ascii_lowercase(Name), Value}
     || Line <- Lines, [Name, Value] <- [binary:split(Line, ~": ")]
    ],
    {Socket, Headers}.

recv_head(Socket, Acc) ->
    case binary:split(Acc, ~"\r\n\r\n") of
        [Head, Rest] ->
            {ok, Head, Rest};
        [_] ->
            {ok, Data} = gen_tcp:recv(Socket, 0, 5000),
            recv_head(Socket, <<Acc/binary, Data/binary>>)
    end.

%% Send one masked frame with a payload under 126 bytes.
ws_send(Socket, Opcode, Payload) ->
    Mask = <<1, 2, 3, 4>>,
    Size = payload_size(byte_size(Payload)),
    Masked = mask(Payload, Mask, <<>>),
    ok = gen_tcp:send(Socket, <<1:1, 0:3, (opcode(Opcode)):4, 1:1, Size/bits, Mask/binary, Masked/binary>>),
    nil.

payload_size(Size) when Size < 126 -> <<Size:7>>;
payload_size(Size) when Size < 65536 -> <<126:7, Size:16>>;
payload_size(Size) -> <<127:7, Size:64>>.

mask(<<Byte, Rest/binary>>, <<M, _/binary>> = Mask, Acc) ->
    <<_, MaskRest/binary>> = Mask,
    mask(Rest, <<MaskRest/binary, M>>, <<Acc/binary, (Byte bxor M)>>);
mask(<<>>, _Mask, Acc) ->
    Acc.

opcode(text) -> 1;
opcode(binary) -> 2;
opcode(close) -> 8;
opcode(ping) -> 9;
opcode(pong) -> 10.

%% Receive one unmasked server frame with a payload under 126 bytes, as
%% `{Opcode, Payload}`.
ws_recv(Socket) ->
    <<_:4, Op:4, 0:1, Size:7>> = recv_exact(Socket, 2),
    true = Size < 126,
    {opcode_name(Op), recv_exact(Socket, Size)}.

%% `Size` bytes, from what the handshake read left over first.
recv_exact(Socket, Size) ->
    Buffer = get({ws_buffer, Socket}),
    case Buffer of
        <<Bytes:Size/binary, Rest/binary>> ->
            _ = put({ws_buffer, Socket}, Rest),
            Bytes;
        _ ->
            {ok, Data} = gen_tcp:recv(Socket, 0, 5000),
            _ = put({ws_buffer, Socket}, <<Buffer/binary, Data/binary>>),
            recv_exact(Socket, Size)
    end.

opcode_name(1) -> text;
opcode_name(2) -> binary;
opcode_name(8) -> close;
opcode_name(9) -> ping;
opcode_name(10) -> pong.

ws_close(Socket) ->
    ok = gen_tcp:close(Socket),
    nil.

%% Send a GET and wait for the response headers, leaving the response
%% open: the socket is returned for the caller to close.
open_get(Port, Path) ->
    {ok, Socket} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [~"GET ", Path, ~" HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n"]),
    {ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Socket, 0, 5000),
    Socket.

%% Send raw request bytes and read the response until the server closes,
%% for requests `httpc` cannot make, such as a chunked upload.
raw_request(Port, Request) ->
    {ok, Socket} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, Request),
    recv_all(Socket, <<>>).

contains(Data, Part) ->
    binary:match(Data, Part) =/= nomatch.

%% Send these bytes and nothing more, and wait for the server to close: what it
%% sent until then, and after how many milliseconds it closed.
until_closed(Port, Bytes) ->
    {ok, Socket} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    Start = erlang:monotonic_time(millisecond),
    ok = gen_tcp:send(Socket, Bytes),
    Data = recv_all(Socket, <<>>),
    {Data, erlang:monotonic_time(millisecond) - Start}.

%% Whether the listener refuses a request for its `max_concurrent_requests`,
%% while the handler holds the one that `Hold` makes, with `hold/0`. A client may
%% try a refused request again, so what `Request` gets in the end says nothing.
%% Both end once the first is let go, so no client is left behind.
throttled(Name, Hold, Request) ->
    true = register(?MODULE, self()),
    {_, HoldRef} = spawn_monitor(fun() -> ended(Hold) end),
    Held =
        receive
            {held, Pid} -> Pid
        after 10000 -> error(nothing_is_held)
        end,
    {_, RequestRef} = spawn_monitor(fun() -> ended(Request) end),
    Throttled = throttled_or_done(binary_to_atom(Name), RequestRef),
    Held ! release,
    _ = [
        receive
            {'DOWN', Ref, process, _, _} -> ok
        after 10000 -> ok
        end
     || Ref <- [HoldRef, RequestRef]
    ],
    true = unregister(?MODULE),
    Throttled.

%% A client that is refused or cut off fails, which says nothing here.
ended(Client) ->
    try
        _ = Client(),
        ok
    catch
        _:_ -> ok
    end.

throttled_or_done(Listener, Ref) ->
    case roadrunner_listener:info(Listener) of
        #{throttled := Count} when Count > 0 ->
            true;
        #{} ->
            receive
                {'DOWN', Ref, process, _, _} = Down ->
                    self() ! Down,
                    #{throttled := Count} = roadrunner_listener:info(Listener),
                    Count > 0
            after 100 -> throttled_or_done(Listener, Ref)
            end
    end.

%% Called by a handler: tell the test, and wait until it lets go.
hold() ->
    ?MODULE ! {held, self()},
    receive
        release -> nil
    after 40000 -> nil
    end.

%% What is logged while `Fun` runs, as text, and the queries of requests that
%% the log's metadata has.
capture_log(Fun) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => self(), level => all}),
    try
        _ = Fun(),
        captured([], [])
    after
        ok = logger:remove_handler(?MODULE)
    end.

captured(Texts, Queries) ->
    receive
        {?MODULE, Text, Query} -> captured([Texts, Text], Queries ++ Query)
    after 500 -> {unicode:characters_to_binary(Texts), Queries}
    end.

log(#{meta := Meta} = Event, #{config := Pid}) ->
    Text = logger_formatter:format(Event, #{}),
    Pid ! {?MODULE, Text, [Query || #{query := Query} <- [Meta]]}.

%% The body of a GET over the Unix socket at `Path`, whose file is then deleted.
unix_get(Path) ->
    {ok, Socket} = gen_tcp:connect({local, Path}, 0, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, ~"GET / HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n"),
    [_Head, Body] = binary:split(recv_all(Socket, <<>>), ~"\r\n\r\n"),
    ok = gen_tcp:close(Socket),
    _ = file:delete(Path),
    Body.

%% The address to bind at `Path`, freed of what a killed run left there.
unix_address(Path) ->
    _ = file:delete(Path),
    {local, Path}.

recv_all(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, Data} -> recv_all(Socket, <<Acc/binary, Data/binary>>);
        {error, closed} -> Acc
    end.

%% Run curl with these arguments and return what it printed, failing the
%% test when curl fails. curl speaks HTTP/2 and HTTP/3, which `httpc` does
%% not.
curl(Args) ->
    Curl = os:find_executable("curl"),
    true = is_list(Curl),
    Port = open_port({spawn_executable, Curl}, [
        {args, Args}, exit_status, binary, stderr_to_stdout
    ]),
    collect_curl(Port, <<>>, 10000).

collect_curl(Port, Acc, Timeout) ->
    receive
        {Port, {data, Data}} -> collect_curl(Port, <<Acc/binary, Data/binary>>, Timeout);
        {Port, {exit_status, 0}} -> Acc;
        {Port, {exit_status, Status}} -> error({curl_failed, Status, Acc})
    after Timeout -> error({curl_timeout, Acc})
    end.

%% `curl/1` for a request that may be refused: curl's exit status then.
try_curl(Args) ->
    try
        {ok, curl(Args)}
    catch
        error:{curl_failed, Status, _Output} -> {error, Status}
    end.

%% The quiche client roadrunner's HTTP/3 interop job runs, pinned by digest.
-define(QUICHE_IMAGE,
    ~"cloudflare/quiche@sha256:25e0f78b133bc11a098ccd70f3ad44d8ac866e269db2f4683e596049b0d4419f"
).

%% One HTTP/3 request, returning the response body. With
%% `ROADRUNNER_GLEAM_H3_CLIENT=docker` it runs quiche in Docker; otherwise
%% the local curl, which must support HTTP/3.
h3_request(Port, Path, Method, Body) ->
    Url = iolist_to_binary([~"https://127.0.0.1:", integer_to_binary(Port), Path]),
    case os:getenv("ROADRUNNER_GLEAM_H3_CLIENT") of
        "docker" -> quiche(Url, Method, Body);
        _ -> curl_h3(Url, Method, Body)
    end.

curl_h3(Url, Method, Body) ->
    case binary:match(curl([~"--version"]), ~"HTTP3") of
        nomatch ->
            error(
                {no_http3_client,
                    ~"the local curl has no HTTP/3: set ROADRUNNER_GLEAM_H3_CLIENT=docker"}
            );
        _ ->
            curl([~"-s", ~"-k", ~"--http3-only", ~"-X", Method | data_args(Body)] ++ [Url])
    end.

data_args(<<>>) -> [];
data_args(Body) -> [~"--data-binary", Body].

quiche(Url, Method, Body) ->
    Dir = filename:join(
        filename:basedir(user_cache, "roadrunner_gleam_h3"),
        integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Dir),
    ok = file:write_file(filename:join(Dir, "body"), Body),
    BodyArgs =
        case Body of
            <<>> -> [];
            _ -> [~"--body", ~"/in/body"]
        end,
    try
        docker(
            [
                ~"run", ~"--rm", ~"--network", ~"host", ~"-v", iolist_to_binary([Dir, ~":/in:ro"]),
                ?QUICHE_IMAGE, ~"quiche-client", ~"--no-verify", ~"--method", Method
            ] ++ BodyArgs ++ [Url]
        )
    after
        ok = file:del_dir_r(Dir)
    end.

%% Docker can take over ten seconds to start the first container on a CI
%% runner. gleeunit gives a whole test 50 seconds, so the limit stays below.
docker(Args) ->
    ok = pull_quiche_once(),
    run_docker(Args, 30000).

%% The first run on a fresh machine downloads the image, which can take
%% longer than one request may: download it once first, with time to spare.
pull_quiche_once() ->
    case persistent_term:get({?MODULE, quiche_pulled}, false) of
        true ->
            ok;
        false ->
            _ = run_docker([~"pull", ?QUICHE_IMAGE], 300000),
            persistent_term:put({?MODULE, quiche_pulled}, true)
    end.

run_docker(Args, Timeout) ->
    Docker = os:find_executable("docker"),
    true = is_list(Docker),
    Port = open_port({spawn_executable, Docker}, [{args, Args}, exit_status, binary]),
    collect_curl(Port, <<>>, Timeout).

%% Whether the server closed the connection, sending nothing first.
ws_closed(Socket) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {error, closed} -> true;
        _ -> false
    end.

%% The calling process's `min_heap_size`: inside a handler, the floor its
%% connection or session runs at.
min_heap_size() ->
    {min_heap_size, Words} = process_info(self(), min_heap_size),
    Words.

default_min_heap_size() ->
    {min_heap_size, Words} = erlang:system_info(min_heap_size),
    Words.

%% `Words` as the emulator stores a `min_heap_size`: rounded up to a step
%% of its heap-size ladder.
rounded_heap_size(Words) ->
    Self = self(),
    _ = spawn_opt(
        fun() -> Self ! {rounded, process_info(self(), min_heap_size)} end,
        [{min_heap_size, Words}]
    ),
    receive
        {rounded, {min_heap_size, Rounded}} -> Rounded
    after 5000 -> error(no_probe)
    end.

%% Grow the calling process's heap: about 40,000 words live until it
%% returns.
alloc() ->
    length(lists:seq(1, 20000)).
