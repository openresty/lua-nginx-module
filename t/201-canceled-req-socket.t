# vim:set ft= ts=4 sw=4 et fdm=marker:

our $SkipReason;
BEGIN {
    $SkipReason = "request sockets require HTTP/1.x"
        if $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3};
}
use Test::Nginx::Socket::Lua $SkipReason ? (skip_all => $SkipReason) : ();
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Text::ParseWords qw(shellwords);

my $test_dir = dirname(abs_path(__FILE__));
require "$test_dir/NginxEvent.pm";
$ENV{TEST_NGINX_CERT_DIR} ||= $test_dir;

my $dir = tempdir(CLEANUP => 1, TMPDIR => 1);
our $EarlyClient = "$dir/early-data-client";
my $build = `$Test::Nginx::Util::NginxBinary -V 2>&1`;
our $DebugEpoll = $^O eq 'linux' && $build =~ /--with-debug\b/
    && t::NginxEvent::uses_epoll($Test::Nginx::Util::NginxBinary);
our $HaveProxy = $build !~ /--without-http_proxy_module/;
our $HaveSslClient = $build =~ /--with-http_ssl_module/
    && eval { require IO::Socket::SSL; 1 };
our $HaveEarlyData = $ENV{TEST_NGINX_VERSION_NUM} >= 1015004
    && $build =~ /--with-http_ssl_module/
    && $build =~ /OpenSSL (?:1\.1\.1|[3-9]\.)/;

if ($HaveEarlyData) {
    my @cc = shellwords($ENV{CC} || 'cc');
    push @cc, '-I', $ENV{OPENSSL_INC} if length($ENV{OPENSSL_INC} || '');
    my @libs = ('-lssl', '-lcrypto');
    if (my $lib = $ENV{OPENSSL_LIB}) {
        unshift @libs, '-L', $lib, '-Xlinker', '-rpath', '-Xlinker', $lib;
    }

    # Distinguish missing client development files from a broken test client.
    if (open my $probe, '|-', @cc, '-x', 'c', '-', '-o', "$dir/probe", @libs) {
        print $probe "#include <openssl/ssl.h>\n",
                     "int main(void) { return SSL_get_early_data_status(0); }\n";
        $HaveEarlyData = close $probe;

    } else {
        $HaveEarlyData = 0;
    }

    if ($HaveEarlyData) {
        system(@cc, "$test_dir/data/early-data-client.c", '-o', $EarlyClient,
               @libs) == 0 or die "failed to build the TLS early-data client";

    } else {
        diag "TLS early-data test requires a compiler and OpenSSL development files";
    }
}

sub read_ok_headers {
    my ($sock) = @_;
    my $line = <$sock>;
    die "missing HTTP 200 response" unless defined $line && $line =~ m{^HTTP/1\.1 200 };
    while (defined($line = <$sock>)) {
        return if $line eq "\r\n";
    }
    die "incomplete HTTP headers";
}

sub tls_upload {
    my ($address, $query, $payload, $shutdown, $tail) = @_;
    my $sock = IO::Socket::SSL->new(PeerAddr => $address, Timeout => 3,
                                    SSL_verify_mode => 0)
        or die "TLS connection failed: " . IO::Socket::SSL::errstr();
    $sock->print("POST /upload?$query HTTP/1.1\r\nHost: localhost\r\n",
                 "Content-Length: 8\r\n\r\n") or die "write failed";
    read_ok_headers($sock);
    my $byte;
    $sock->read($byte, 1) == 1 && $byte eq "A" or die "reader was not canceled";

    if (length $payload) {
        $sock->print($payload) or die "upload write failed";
    }
    $sock->read($byte, 1) == 1 && $byte eq "B" or die "body was not drained";

    if ($shutdown) {
        # Send close_notify while keeping TCP open for the server's response.
        $sock->stop_SSL(SSL_fast_shutdown => 1) or die "TLS shutdown failed";
        my $n = $sock->read($byte, 1);
        die "failed to read after TLS shutdown: $!" unless defined $n;
        return $n ? "handler finished" : "closed";
    }

    $sock->read($byte, 1) == 1 && $byte eq "C" or die "first response incomplete";
    if (defined $tail) {
        $sock->print($tail) or die "pipeline write failed";
    }
    read_ok_headers($sock);
    my $line = <$sock>;
    die "missing pipelined response body" unless defined $line;
    chomp $line;
    return $line;
}

sub tls_pipeline {
    my ($address, $size, $shutdown, $split) = @_;
    my $next = "GET /next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nX-Pad: ";
    $next .= "x" x ($size - length($next) - 4) . "\r\n\r\n";
    my $tail;
    if (defined $split) {
        $tail = substr($next, $split, length($next), "");
    }
    return tls_upload($address, "size=$size", "12345678" . $next, $shutdown, $tail);
}

repeat_each(1);
plan 'no_plan';
no_long_string();
run_tests();

__DATA__

=== TEST 1: redirected handler sees the disconnect after a partial body
--- config
    location = /cancel {
        content_by_lua_block {
            local sock = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            return ngx.exec("/work")
        }
    }

    location = /work {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            assert(ngx.on_abort(function()
                ngx.log(ngx.INFO, "redirect drained ",
                        tonumber(ngx.var.request_length) - start)
                ngx.exit(444)
            end))
            ngx.sleep(2)
        }
    }
--- request eval
[["POST /cancel\n", { value => "abc", delay_before => 0.1 }]]
--- more_headers
Content-Length: 8
--- error_log: redirect drained 3
--- no_error_log
[error]
--- abort
--- timeout: 0.3
--- wait: 0.1
--- ignore_response



=== TEST 2: bytes arriving on a detached raw socket cannot hide a disconnect
--- http_config
    lua_shared_dict raw_abort 64k;
--- config
    location = /cancel {
        lua_check_client_abort on;
        lua_socket_log_errors off;
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))
            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            assert(ngx.on_abort(function()
                local data, err = sock:receive(1)
                assert(data == nil and err == "closed", err)
                assert(ngx.shared.raw_abort:set("closed", true))
                ngx.exit(444)
            end))
            assert(ngx.shared.raw_abort:set("ready", true))
            ngx.sleep(10)
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.raw_abort
            state:delete("ready")
            state:delete("closed")

            local function wait_for(key)
                local deadline = ngx.now() + 5
                while not state:get(key) do
                    assert(ngx.now() < deadline, "timed out waiting for " .. key)
                    ngx.sleep(0.01)
                end
            end

            local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
            assert(sock:send("GET /cancel HTTP/1.1\r\nHost: localhost\r\n\r\n"))
            wait_for("ready")
            local payload = string.rep("raw bytes", tonumber(ngx.var.arg_chunks))
            assert(sock:send(payload))
            assert(sock:close())
            wait_for("closed")
            ngx.say("detached raw socket closed")
        }
    }
--- request eval
# mockeagain transports one byte at a time.
"GET /t?chunks=" . ($ENV{MOCKEAGAIN} ? 128 : 12000)
--- response_body
detached raw socket closed
--- no_error_log
[error]
--- timeout: 12



=== TEST 3: a pipelined request cannot hide a later disconnect
--- config
    location = /cancel {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local sock = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            assert(ngx.on_abort(function()
                ngx.log(ngx.INFO, "body bytes before disconnect ",
                        tonumber(ngx.var.request_length) - start)
                ngx.exit(444)
            end))
            ngx.sleep(2)
        }
    }
--- request eval
[map {
    my $next = "POST /next HTTP/1.1\r\nHost: localhost\r\nContent-Length: $_\r\n\r\n";
    ["POST /cancel\n", { value => "12345678" . $next . ("x" x $_), delay_before => 0.1 }]
} (0, 20000)]
--- more_headers
Content-Length: 8
Connection: keep-alive
--- error_log: body bytes before disconnect 8
--- no_error_log
[error]
--- abort
--- timeout: 0.3
--- wait: 0.2
--- ignore_response



=== TEST 4: reuse a TLS connection after canceling a reader during early data
--- http_config
    lua_shared_dict early 64k;
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        ssl_certificate $TEST_NGINX_CERT_DIR/cert/test.crt;
        ssl_certificate_key $TEST_NGINX_CERT_DIR/cert/test.key;
        ssl_protocols TLSv1.3;
        ssl_session_cache shared:TLS:1m;
        ssl_early_data on;
        client_header_buffer_size 128;
        large_client_header_buffers 4 512;

        location = /warm { return 200 "warm"; }

        location = /reset {
            content_by_lua_block {
                local dict = ngx.shared.early
                dict:delete("canceled")
                dict:delete("drained")
                dict:delete("released")
                ngx.header.content_length = 4
                ngx.print("warm")
            }
        }

        location = /release {
            content_by_lua_block {
                ngx.shared.early:set("released", true)
                ngx.header.content_length = 2
                ngx.print("ok")
            }
        }

        location = /next {
            content_by_lua_block {
                while not ngx.shared.early:get("released") do
                    ngx.sleep(0.01)
                end
                ngx.header.content_length = 4
                ngx.print("next")
            }
        }

        location ~ ^/(canceled|drained)$ {
            content_by_lua_block {
                local stage = ngx.var.uri:sub(2)
                while not ngx.shared.early:get(stage) do
                    ngx.sleep(0.01)
                end
                ngx.header.content_length = 2
                ngx.print("ok")
            }
        }

        location = /early {
            lua_check_client_abort on;
            content_by_lua_block {
                assert(ngx.var.ssl_early_data == "1")
                local start = tonumber(ngx.var.request_length)
                local sock = assert(ngx.req.socket())
                local reader = ngx.thread.spawn(function()
                    return sock:receive(8)
                end)
                assert(ngx.thread.kill(reader))
                ngx.shared.early:set("canceled", true)

                while tonumber(ngx.var.request_length) - start < 8 do
                    ngx.sleep(0.01)
                end
                ngx.shared.early:set("drained", true)
                if ngx.var.arg_size == "512" then
                    -- With no excess input the monitor can finish the handshake.
                    while ngx.var.ssl_early_data do
                        ngx.sleep(0.01)
                    end
                end

                ngx.header.content_length = 4
                ngx.print("done")
            }
        }
    }
--- config
    location = /t { return 200 "127.0.0.1:$TEST_NGINX_RAND_PORT_1"; }
--- request
GET /t
--- response_body_filters eval
sub {
    return system($main::EarlyClient, shift) == 0
           ? "reused\n" : "client failed\n";
}
--- response_body
reused
--- no_error_log
[crit]
--- skip_eval: 3: !$main::HaveEarlyData



=== TEST 5: preserve a pipelined request larger than the header buffer on keepalive
--- config
    client_header_buffer_size 128;
    large_client_header_buffers 1 512;

    location = /upload {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local sock = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            ngx.header.content_length = 2
            ngx.print("A")
            assert(ngx.flush(true))
            while tonumber(ngx.var.request_length) == start do
                ngx.sleep(0.01)
            end
            assert(tonumber(ngx.var.request_length) - start == 8)
            assert(ngx.req.raw_header() == "POST /upload HTTP/1.1\r\n"
                   .. "Host: localhost\r\nContent-Length: 8\r\n\r\n")
            ngx.print("B")
        }
    }

    location = /next {
        content_by_lua_block {
            assert(ngx.var.pipe == "p")
            if ngx.req.get_method() == "GET" then
                assert(ngx.req.get_headers()["X-Pad"] == string.rep("x", 479))
            else
                ngx.req.read_body()
                assert(ngx.req.get_body_data() == string.rep("z", 3000))
            end
            ngx.header.content_length = 4
            ngx.print("next")
        }
    }

    location = /t {
        content_by_lua_block {
            local function headers(sock, status)
                local line = assert(sock:receive())
                assert(line == status, line)
                while assert(sock:receive()) ~= "" do end
            end

            local upload = "POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                           .. "Content-Length: 8\r\n\r\n"
            local function pipeline(request, status, repeat_upload)
                local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
                assert(sock:send(upload))
                headers(sock, "HTTP/1.1 200 OK")
                assert(sock:receive(1) == "A")
                if repeat_upload then
                    assert(sock:send("12345678" .. upload))
                    assert(sock:receive(1) == "B")
                    headers(sock, "HTTP/1.1 200 OK")
                    assert(sock:receive(1) == "A")
                end
                assert(sock:send("12345678" .. request))
                assert(sock:receive(1) == "B")
                headers(sock, status)
                if status == "HTTP/1.1 200 OK" then
                    ngx.say(assert(sock:receive(4)))
                else
                    ngx.say(status)
                end
                assert(sock:close())
            end

            pipeline("POST /next HTTP/1.1\r\nHost: localhost\r\n"
                     .. "Content-Length: 3000\r\nConnection: close\r\n\r\n"
                     .. string.rep("z", 3000), "HTTP/1.1 200 OK")

            local get = "GET /next HTTP/1.1\r\nHost: localhost\r\n"
                        .. "Connection: close\r\nX-Pad: "
            pipeline(get .. string.rep("x", 479) .. "\r\n\r\n", "HTTP/1.1 200 OK", true)
            pipeline(get .. string.rep("x", 479) .. "\r\nY-Pad: "
                     .. string.rep("y", 100) .. "\r\n\r\n", "HTTP/1.1 400 Bad Request")
            pipeline(get .. string.rep("x", 512) .. "\r\n\r\n",
                     "HTTP/1.1 400 Bad Request")
        }
    }
--- request
GET /t
--- response_body
next
next
HTTP/1.1 400 Bad Request
HTTP/1.1 400 Bad Request
--- no_error_log
[error]



=== TEST 6: a raw socket can take over preread bytes after body cancellation
--- config
    client_header_buffer_size 128;
    large_client_header_buffers 1 512;

    location = /take {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local body = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return body:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            while tonumber(ngx.var.request_length) - start < 8 do
                ngx.sleep(0.01)
            end

            local raw = assert(ngx.req.socket(true))
            local bytes = assert(raw:receive(4))
            assert(raw:receive(512) == string.rep("x", 512))
            assert(raw:send("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n"
                            .. "Connection: close\r\n\r\n" .. bytes))
        }
    }
--- request eval
[["POST /take\n", { value => "12345678next" . ("x" x 512), delay_before => 0.1 }]]
--- more_headers
Content-Length: 8
Connection: close
--- response_body chomp
next
--- no_error_log
[error]



=== TEST 7: a request finishing before its body drains closes the connection
--- config
    location = /stop {
        lua_check_client_abort on;
        content_by_lua_block {
            local body = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return body:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            ngx.header.content_length = 2
            ngx.print("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
            sock:settimeout(1000)
            assert(sock:send("POST /stop HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Content-Length: 8\r\n\r\n"))
            assert(sock:receive() == "HTTP/1.1 200 OK")
            while assert(sock:receive()) ~= "" do end
            assert(sock:receive(2) == "ok")
            local data, err = sock:receive(1)
            assert(data == nil and err == "closed", err)
            ngx.say(err)
        }
    }
--- request
GET /t
--- response_body
closed
--- no_error_log
[error]



=== TEST 8: TLS close_notify after canceling a request-body read
--- http_config
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        ssl_certificate $TEST_NGINX_CERT_DIR/cert/test.crt;
        ssl_certificate_key $TEST_NGINX_CERT_DIR/cert/test.key;
        keepalive_timeout 0;

        location = /upload {
            lua_check_client_abort on;
            content_by_lua_block {
                local start = tonumber(ngx.var.request_length)
                local sent = tonumber(ngx.var.arg_sent)
                local sock = assert(ngx.req.socket())
                local reader = ngx.thread.spawn(function()
                    return sock:receive(8)
                end)
                assert(ngx.thread.kill(reader))
                assert(ngx.on_abort(function()
                    assert(tonumber(ngx.var.request_length) - start == sent)
                    ngx.log(ngx.INFO, "TLS abort after ", sent, " body bytes")
                    ngx.exit(444)
                end))

                ngx.header.content_length = 3
                ngx.print("A")
                assert(ngx.flush(true))
                local deadline = ngx.now() + 1
                while tonumber(ngx.var.request_length) - start < sent do
                    assert(ngx.now() < deadline, "canceled body was not drained")
                    ngx.sleep(0.01)
                end

                ngx.print("B")
                assert(ngx.flush(true))
                ngx.sleep(1)
                ngx.print("C")
            }
        }
    }
--- config
    location = /t { return 200 "127.0.0.1:$TEST_NGINX_RAND_PORT_1"; }
--- request
GET /t
--- response_body_filters eval
sub {
    my $address = shift;
    local $SIG{ALRM} = sub { die "TLS shutdown timed out" };
    alarm 8;
    my @results = map { main::tls_upload($address, "sent=$_", "x" x $_, 1) }
                  (0, 3, 8);
    alarm 0;
    return (CORE::join "\n", @results) . "\n";
}
--- response_body
closed
closed
closed
--- grep_error_log eval: qr/TLS abort after \d+ body bytes/
--- grep_error_log_out
TLS abort after 0 body bytes
TLS abort after 3 body bytes
TLS abort after 8 body bytes
--- no_error_log
[error]
--- skip_eval: 4: !$main::HaveSslClient



=== TEST 9: a partial upload disconnect ends the request without an on_abort callback
--- config
    location = /cancel {
        lua_check_client_abort on;
        content_by_lua_block {
            local sock = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            ngx.sleep(2)
        }
        log_by_lua_block {
            ngx.log(ngx.NOTICE, "canceled upload finalized with ", ngx.var.status)
        }
    }
--- request eval
[["POST /cancel\n", { value => "abc", delay_before => 0.1 }]]
--- more_headers
Content-Length: 8
--- abort
--- timeout: 0.3
--- wait: 0.1
--- ignore_response
--- grep_error_log eval: qr/canceled upload finalized with \d+/
--- grep_error_log_out
canceled upload finalized with 499
--- no_error_log
[error]



=== TEST 10: TLS shutdown at the pipeline buffer limit preserves pending input
--- http_config
    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 ssl;
        ssl_certificate $TEST_NGINX_CERT_DIR/cert/test.crt;
        ssl_certificate_key $TEST_NGINX_CERT_DIR/cert/test.key;
        client_header_buffer_size 128;
        large_client_header_buffers 1 512;

        location = /upload {
            lua_check_client_abort on;
            content_by_lua_block {
                local start = tonumber(ngx.var.request_length)
                local body = assert(ngx.req.socket())
                local reader = ngx.thread.spawn(function() return body:receive(8) end)
                assert(ngx.thread.kill(reader))
                assert(ngx.on_abort(function()
                    ngx.log(ngx.INFO, "pipeline TLS shutdown ", ngx.var.arg_size)
                    ngx.exit(444)
                end))

                ngx.header.content_length = 3
                ngx.print("A")
                assert(ngx.flush(true))
                while tonumber(ngx.var.request_length) - start < 8 do
                    ngx.sleep(0.01)
                end
                ngx.print("B")
                assert(ngx.flush(true))
                ngx.sleep(0.4)
                ngx.print("C")
            }
        }
        location = /next { return 200 "next\n"; }
    }
--- config
    location = /t { return 200 "127.0.0.1:$TEST_NGINX_RAND_PORT_1"; }
--- request
GET /t
--- response_body_filters eval
sub {
    my $address = shift;
    local $SIG{ALRM} = sub { die "TLS pipeline timed out" };
    alarm 8;
    my @results = (main::tls_pipeline($address, 511, 1),
                   main::tls_pipeline($address, 512, 1),
                   main::tls_pipeline($address, 513, 0),
                   main::tls_pipeline($address, 546, 0),
                   # Finish the next header after the pending 1-byte read
                   # has passed from the monitor to the keepalive reader.
                   main::tls_pipeline($address, 513, 0, 512));
    alarm 0;
    return (CORE::join "\n", @results) . "\n";
}
--- response_body
closed
closed
next
next
next
--- grep_error_log eval: qr/pipeline TLS shutdown \d+/
--- grep_error_log_out
pipeline TLS shutdown 511
pipeline TLS shutdown 512
--- no_error_log
[error]
--- skip_eval: 4: !$main::HaveSslClient



=== TEST 11: a proxy upgrade can consume input buffered during access
--- config
    location = /upgrade {
        lua_check_client_abort on;
        access_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local body = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function() return body:receive(8) end)
            assert(ngx.thread.kill(reader))
            while tonumber(ngx.var.request_length) - start < 8 do
                ngx.sleep(0.01)
            end
        }
        proxy_http_version 1.1;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Connection upgrade;
        proxy_set_header Upgrade $http_upgrade;
        proxy_pass http://127.0.0.1:$server_port/backend;
    }

    location = /backend {
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))
            assert(sock:send("HTTP/1.1 101 Switching Protocols\r\n"
                             .. "Connection: upgrade\r\nUpgrade: echo\r\n\r\n"))
            local data = assert(sock:receive(4))
            assert(sock:send(data))
        }
    }

    location = /t {
        content_by_lua_block {
            local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
            sock:settimeout(1000)
            assert(sock:send("POST /upgrade HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Connection: upgrade\r\nUpgrade: echo\r\n"
                             .. "Expect: 100-continue\r\nContent-Length: 8\r\n\r\n"))
            assert(sock:receive() == "HTTP/1.1 100 Continue")
            assert(sock:receive() == "")
            assert(sock:send("12345678PING"))
            local status = assert(sock:receive())
            assert(status == "HTTP/1.1 101 Switching Protocols", status)
            while assert(sock:receive()) ~= "" do end
            ngx.say(assert(sock:receive(4)))
        }
    }
--- request
GET /t
--- response_body
PING
--- no_error_log
[error]
--- skip_eval
3: !$main::HaveProxy || ($ENV{MOCKEAGAIN} // "") =~ /w/i
# Forced short writes break the interim 100 response and can let the core
# proxy send upgraded data before it has flushed the rest of the 101 headers.



=== TEST 12: abort monitoring uses edge-triggered reads with deferred accept
--- log_level: debug
--- config
    listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1 deferred;

    location = /upload {
        lua_check_client_abort on;
        content_by_lua_block {
            local sock = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function()
                return sock:receive(1)
            end)
            assert(ngx.thread.kill(reader))
            ngx.say("canceled")
        }
    }

    location = /t {
        content_by_lua_block {
            local sock = assert(ngx.socket.connect("127.0.0.1", $TEST_NGINX_RAND_PORT_1))
            assert(sock:send("POST /upload HTTP/1.0\r\nContent-Length: 1\r\n\r\n"))
            while assert(sock:receive()) ~= "" do end
            ngx.say(assert(sock:receive()))
        }
    }
--- request
GET /t
--- response_body
canceled
--- grep_error_log eval
qr{\*\d+ (?:epoll add event: fd:\d+ op:1 ev:\w+|http finalize request: \S+, "/upload\?")}
--- grep_error_log_out eval
# Match EPOLLET on the connection that served /upload.
qr{^(\*\d+) epoll add event: fd:\d+ op:1 ev:8000(?:20|00)01\n.*?^\1 http finalize request:}ms
--- no_error_log
[error]
--- skip_eval: 4: !$main::DebugEpoll



=== TEST 13: distinguish buffered requests from later keepalive requests
--- http_config
    log_format pipe_status '$status pipe=$pipe $server_protocol';
    lua_shared_dict pipe_log 64k;
--- config
    access_log logs/access.log pipe_status;
    error_page 400 = @bad_request;
    location @bad_request { return 400 "$pipe"; }

    location = /upload {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local body = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function() return body:receive(1) end)
            assert(ngx.thread.kill(reader))
            ngx.header.content_length = 2
            ngx.print("A")
            assert(ngx.flush(true))
            while tonumber(ngx.var.request_length) == start do
                ngx.sleep(0.01)
            end
            -- Let the abort monitor finish reading the pipelined headers,
            -- including when mockeagain delivers just one byte per event.
            ngx.sleep(0.05)
            ngx.print("B")
        }
    }

    location = /pipe { return 200 "$pipe"; }
    location = /logged { return 201 "ok"; }

    location = /last {
        keepalive_requests 3;
        return 200 "$pipe";
        log_by_lua_block { ngx.shared.pipe_log:set("last", true) }
    }

    location = /t {
        content_by_lua_block {
            local function headers(sock, status)
                assert(sock:receive() == status)
                while assert(sock:receive()) ~= "" do end
            end

            local function upload(next_requests)
                local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
                assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                                 .. "Content-Length: 1\r\n\r\n"))
                headers(sock, "HTTP/1.1 200 OK")
                assert(sock:receive(1) == "A")
                assert(sock:send("x" .. next_requests))
                assert(sock:receive(1) == "B")
                return sock
            end

            for _, version in ipairs({"1.1", "1.2"}) do
                local get = "GET /pipe HTTP/" .. version .. "\r\nHost: localhost\r\n\r\n"
                local sock = upload(get .. get)
                for i = 1, 2 do
                    headers(sock, "HTTP/1.1 200 OK")
                    ngx.say(assert(sock:receive(1)))
                end

                assert(sock:send(get))
                headers(sock, "HTTP/1.1 200 OK")
                ngx.say(assert(sock:receive(1)))
                assert(sock:close())
            end

            local sock = upload("GET /pipe HTTP/1.1\r\n\r\n")
            headers(sock, "HTTP/1.1 400 Bad Request")
            ngx.say(assert(sock:receive(1)))
            assert(sock:close())

            sock = upload("GET /logged HTTP/1.2\r\nHost: localhost\r\n\r\n")
            headers(sock, "HTTP/1.1 201 Created")
            assert(sock:receive(2) == "ok")

            if ngx.config.nginx_version < 1023004 then
                assert(sock:close())
                return
            end

            local log = ngx.shared.pipe_log
            log:delete("last")
            assert(sock:send("GET /last HTTP/1.1\r\nHost: localhost\r\n\r\n"))
            headers(sock, "HTTP/1.1 200 OK")
            assert(sock:receive(1) == ".")
            local data, err = sock:receive(1)
            assert(data == nil and err == "closed", err)
            -- Lingering close sends FIN but keeps reading until we close.
            assert(not log:get("last"), "closed immediately")
            assert(sock:close())
            local deadline = ngx.now() + 1
            while not log:get("last") do
                assert(ngx.now() < deadline, "request was not finalized")
                ngx.sleep(0.01)
            end
        }
    }
--- request
GET /t
--- response_body
p
p
.
p
p
.
p
--- access_log
201 pipe=p HTTP/1.2
400 pipe=p HTTP/1.1
--- no_error_log
[error]



=== TEST 14: a redirect enables monitoring after the canceled body is ready
--- http_config
    lua_shared_dict upload 64k;
--- config
    location = /cancel {
        lua_check_client_abort off;
        content_by_lua_block {
            local body = assert(ngx.req.socket())
            local reader = ngx.thread.spawn(function() return body:receive(4) end)
            assert(ngx.thread.kill(reader))
            assert(ngx.shared.upload:set("ready", true))
            while not ngx.shared.upload:get("sent") do
                ngx.sleep(0.01)
            end
            return ngx.exec("/resume", { start = ngx.var.request_length })
        }
    }

    location = /resume {
        lua_check_client_abort on;
        content_by_lua_block {
            local start = tonumber(ngx.var.arg_start)
            local deadline = ngx.now() + 1
            while tonumber(ngx.var.request_length) - start < 4
                  and ngx.now() < deadline do
                ngx.sleep(0.01)
            end
            ngx.header.content_length = 1
            ngx.print(tonumber(ngx.var.request_length) - start)
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.upload
            state:delete("ready")
            state:delete("sent")
            local sock = assert(ngx.socket.connect("127.0.0.1", ngx.var.server_port))
            assert(sock:send("POST /cancel HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Content-Length: 4\r\n\r\n"))
            local deadline = ngx.now() + 1
            while not state:get("ready") do
                assert(ngx.now() < deadline, "body reader was not canceled")
                ngx.sleep(0.01)
            end
            assert(sock:send("1234"))
            assert(state:set("sent", true))
            assert(sock:receive() == "HTTP/1.1 200 OK")
            while assert(sock:receive()) ~= "" do end
            ngx.say(assert(sock:receive(1)))
            assert(sock:close())
        }
    }
--- request
GET /t
--- response_body
4
--- no_error_log
[error]
