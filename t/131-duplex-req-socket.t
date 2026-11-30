# vim:set ft= ts=4 sw=4 et fdm=marker:

our $SkipReason;

BEGIN {
    if (!defined $ENV{LD_PRELOAD}) {
        $ENV{LD_PRELOAD} = '';
    }

    if ($ENV{LD_PRELOAD} !~ /\bmockeagain\.so\b/) {
        $ENV{LD_PRELOAD} = "mockeagain.so $ENV{LD_PRELOAD}";
    }

    if ($ENV{MOCKEAGAIN} eq 'r') {
        $ENV{MOCKEAGAIN} = 'rw';

    } else {
        $ENV{MOCKEAGAIN} = 'w';
    }

    $ENV{TEST_NGINX_EVENT_TYPE} = 'poll';
    $ENV{MOCKEAGAIN_WRITE_TIMEOUT_PATTERN} = 'slow';

    $SkipReason = "request sockets require HTTP/1.x"
        if $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3};
}

use Test::Nginx::Socket::Lua $SkipReason ? (skip_all => $SkipReason) : ();

log_level('debug');

repeat_each(2);

plan 'no_plan';

run_tests();

__DATA__

=== TEST 1: raw downstream cosocket used in two different threads. See issue #481
--- config
    lua_socket_read_timeout 1ms;
    lua_socket_send_timeout 1s;
    lua_socket_log_errors off;

    location /t {
        content_by_lua '
            local function reader(req_socket)
               -- First we receive in a blocking fashion so that ctx->downstream_co_ctx will be changed
               local data, err, partial = req_socket:receive(1)
               if err ~= "timeout" then
                  ngx.log(ngx.ERR, "Did not get timeout in the receiving thread!")
                  return
               end

               -- Now, sleep so that coctx->data is changed to sleep handler
               ngx.sleep(1)
            end

            local function writer(req_socket)
               -- send in a slow manner with a low timeout, so that the timeout handler will be
               local bytes, err = req_socket:send("slow!!!")
               if err ~= "timeout" then
                  return error("Did not get timeout in the sending thread!")
               end
            end

            local req_socket, err = ngx.req.socket(true)
            if req_socket == nil then
               ngx.status = 500
               return error("Unable to get request socket:" .. (err or "nil"))
            end

            local writer_thread = ngx.thread.spawn(writer, req_socket)
            local reader_thread = ngx.thread.spawn(reader, req_socket)

            ngx.thread.wait(writer_thread)
            ngx.thread.wait(reader_thread)
            print("The two threads finished")
';
        }
--- request
POST /t
--- more_headers
Content-Length: 1
--- no_error_log
[error]
--- error_log: The two threads finished
--- wait: 0.1
--- ignore_response
--- timeout: 10



=== TEST 2: normal downstream cosocket used in two different threads. See issue #481
--- config
    lua_socket_read_timeout 1ms;
    lua_socket_send_timeout 1s;
    lua_socket_log_errors off;
    send_timeout 1s;

    location /t {
        content_by_lua '
            local function reader(req_socket)
               -- First we receive in a blocking fashion so that ctx->downstream_co_ctx will be changed
               local data, err, partial = req_socket:receive(1)
               if err ~= "timeout" then
                  ngx.log(ngx.ERR, "Did not get timeout in the receiving thread!")
                  return
               end

               -- Now, sleep so that coctx->data is changed to sleep handler
               ngx.sleep(1)
            end

            local function writer(req_socket)
               -- send in a slow manner with a low timeout, so that the timeout handler will be
               ngx.sleep(0.3)
               ngx.say("slow!!!")
               ngx.flush(true)
            end

            local req_socket, err = ngx.req.socket()
            if req_socket == nil then
               ngx.status = 500
               return error("Unable to get request socket:" .. (err or "nil"))
            end

            local writer_thread = ngx.thread.spawn(writer, req_socket)
            local reader_thread = ngx.thread.spawn(reader, req_socket)

            ngx.thread.wait(writer_thread)
            ngx.thread.wait(reader_thread)
            print("The two threads finished")
';
        }
--- request
POST /t
--- more_headers
Content-Length: 1
--- no_error_log
[error]
--- error_log: The two threads finished
--- wait: 0.1
--- ignore_response
--- timeout: 10



=== TEST 3: canceling a raw reader wakes the pending writer
--- config
    lua_socket_log_errors off;

    location = /child {
        content_by_lua_block {
            ngx.sleep(0.05)
        }
    }

    location /t {
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))
            local writer = ngx.thread.spawn(function()
                local bytes, err = sock:send("slow")
                assert(bytes == nil and err == "closed", err)
                ngx.log(ngx.INFO, "writer resumed in ", ngx.var.uri)
            end)
            local reader = ngx.thread.spawn(function()
                return sock:receive(1)
            end)
            assert(ngx.thread.kill(reader))
            ngx.location.capture("/child")
            assert(ngx.thread.wait(writer))
        }
    }
--- request
POST /t
--- more_headers
Content-Length: 8
--- no_error_log
[error]
--- error_log eval: qr{writer resumed in /t, .*request: "POST /t HTTP/1\.1", host:}
--- ignore_response



=== TEST 4: canceling a raw writer returns partial input to the reader
--- config
    lua_socket_log_errors off;

    location /t {
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))

            -- The last "b" rules out the first "xab" as a delimiter start.
            -- The iterator returns those three bytes and retains the second
            -- "xab" for the next reader, even with one-byte socket reads.
            local prime = assert(sock:receiveuntil("xabxa!"))
            assert(prime(3) == "xab")

            local iter = assert(sock:receiveuntil("abc"))
            local reader = ngx.thread.spawn(function()
                return iter()
            end)
            local writer = ngx.thread.spawn(function()
                return sock:send("slow")
            end)
            assert(ngx.thread.kill(writer))
            local ok, data, err, partial = ngx.thread.wait(reader)
            assert(ok and data == nil and err == "closed", err)
            assert(partial == "xab", partial)
            ngx.log(ngx.INFO, "cancel complete")
        }
    }
--- request eval
"POST /t\nxabxab"
--- more_headers
Content-Length: 8
--- no_error_log
[error]
--- error_log: cancel complete
--- ignore_response



=== TEST 5: canceling a pending body read restores client abort monitoring
--- config
    lua_check_client_abort on;
    lua_socket_log_errors off;

    location /t {
        content_by_lua_block {
            local start = tonumber(ngx.var.request_length)
            local sock = assert(ngx.req.socket())
            assert(ngx.on_abort(function()
                assert(tonumber(ngx.var.request_length) - start
                       == tonumber(ngx.var.arg_sent))
                local data, err = sock:receive(1)
                assert(data == nil and err == "closed", err)
                ngx.log(ngx.INFO, "client abort after reader cancellation")
                ngx.exit(444)
            end))

            local reader = ngx.thread.spawn(function()
                return sock:receive(8)
            end)
            assert(ngx.thread.kill(reader))
            ngx.sleep(1)
        }
    }
--- request eval
[
    "POST /t?sent=0",
    ["POST /t?sent=3\n", { value => "123", delay_before => 0.1 }],
    ["POST /t?sent=8\n", { value => "123", delay_before => 0.1 },
                         { value => "45678", delay_before => 0.1 }],
]
--- more_headers
Content-Length: 8
--- no_error_log
[error]
--- grep_error_log: client abort after reader cancellation
--- grep_error_log_out
client abort after reader cancellation
--- timeout: 0.2
--- abort
--- wait: 0.1
--- ignore_response



=== TEST 6: cancel both raw socket operations before the close notification
--- config
    lua_socket_log_errors off;

    location /t {
        content_by_lua_block {
            local sock = assert(ngx.req.socket(true))
            local reader = ngx.thread.spawn(function()
                return sock:receive(1)
            end)
            local writer = ngx.thread.spawn(function()
                return sock:send("slow")
            end)

            assert(ngx.thread.kill(reader))
            assert(ngx.thread.kill(writer))
            ngx.sleep(0.01)
            local bytes, err = sock:send("done")
            assert(bytes == nil and err == "closed", err)
            ngx.log(ngx.INFO, "both canceled")
        }
    }
--- request
POST /t
--- more_headers
Content-Length: 8
--- no_error_log
[error]
--- error_log: both canceled
--- ignore_response
