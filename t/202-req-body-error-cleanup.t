# vim:set ft= ts=4 sw=4 et fdm=marker:

use Test::Nginx::Socket::Lua;

my $nginx_v = `$Test::Nginx::Util::NginxBinary -V 2>&1`;
our $SkipH2 = ($nginx_v !~ /--with-http_v2_module/
               || ($ENV{TEST_NGINX_VERSION_NUM} || 1025001) < 1025001
               || $ENV{TEST_NGINX_USE_HTTP3}) ? 1 : 0;
our $SkipImageFilter = ($nginx_v !~ /--with-http_image_filter_module/
                        || $ENV{TEST_NGINX_USE_HTTP2}
                        || $ENV{TEST_NGINX_USE_HTTP3}) ? 1 : 0;

repeat_each(2);
workers(1);
log_level('info');
no_long_string();

plan tests => repeat_each() * (blocks() * 6 + 2);

run_tests();

__DATA__

=== TEST 1: 413 during ngx.req.read_body() aborts pending cosocket before non-Lua error_page
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /backend {
        content_by_lua_block {
            assert(ngx.shared.state:set("armed", true))
            ngx.sleep(0.04)
            ngx.print(string.rep("B", 16384))
        }
    }

    location = /err_upstream {
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 413
            ngx.print("custom 413 proxy body")
        }
    }

    location = /err_proxy {
        internal;
        proxy_pass http://127.0.0.1:$server_port/err_upstream;
    }

    location = /upload {
        client_max_body_size 1k;
        lua_socket_buffer_size 1k;
        error_page 400 413 /err_proxy;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.001)
                local s = ngx.socket.tcp()
                s:settimeout(2000)
                assert(s:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(s:send("GET /backend HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                s:receive("*a")
                ngx.shared.state:set("ghost", true)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Transfer-Encoding: chunked\r\n"
                             .. "Connection: close\r\n\r\n"))

            local deadline = ngx.now() + 2
            while not state:get("armed") do
                assert(ngx.now() < deadline, "cosocket did not arm")
                ngx.sleep(0.001)
            end

            assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
            local resp, err = sock:receive("*a")
            assert(resp, err)
            assert(sock:close())

            ngx.say("status_413: ", resp:find("^HTTP/1%.1 413 ") ~= nil)
            ngx.say("body_ok: ", resp:find("custom 413 proxy body", 1, true) ~= nil)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
status_413: true
body_ok: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 2: 413 during ngx.req.read_body() marks plain coroutine.create() capture waiters dead
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /slow_sub {
        internal;
        content_by_lua_block {
            assert(ngx.shared.state:set("armed", true))
            ngx.sleep(0.05)
            ngx.print("slow_sub_ok")
        }
    }

    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 413
            ngx.print("plain_coro_413")
        }
    }

    location = /upload_no_errpage {
        client_max_body_size 1k;

        content_by_lua_block {
            ngx.thread.spawn(function()
                local co = coroutine.create(function()
                    ngx.location.capture("/slow_sub")
                    ngx.shared.state:set("ghost", true)
                end)
                coroutine.resume(co)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /upload_errpage {
        client_max_body_size 1k;
        error_page 413 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                local co = coroutine.create(function()
                    ngx.location.capture("/slow_sub")
                    ngx.shared.state:set("ghost", true)
                end)
                coroutine.resume(co)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            for _, uri in ipairs({ "/upload_no_errpage", "/upload_errpage" }) do
                state:delete("armed")

                local sock = ngx.socket.tcp()
                sock:settimeout(3000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send("POST " .. uri .. " HTTP/1.1\r\nHost: localhost\r\n"
                                 .. "Transfer-Encoding: chunked\r\n"
                                 .. "Connection: close\r\n\r\n"))

                local deadline = ngx.now() + 2
                while not state:get("armed") do
                    assert(ngx.now() < deadline, "plain coroutine capture did not arm")
                    ngx.sleep(0.001)
                end

                assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
                local resp = assert(sock:receive("*a"))
                assert(sock:close())
                assert(resp:find("^HTTP/1%.1 413 ") ~= nil,
                       "unexpected status for " .. uri .. ": " .. tostring(resp))
                ngx.sleep(0.08)
            end

            ngx.say("plain_coro_ok: true")
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
plain_coro_ok: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 3: ngx.req.set_uri(uri, true) preserves run_thread_depth across filter_finalize
--- skip_eval: 6: $::SkipImageFilter
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /jump_hf {
        rewrite_by_lua_block {
            ngx.req.set_uri("/dest_hf", true)
        }
    }

    location = /dest_hf {
        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.say("hello")
        }
        header_filter_by_lua_block {
            ngx.exit(403)
        }
    }

    location = /jump_img {
        rewrite_by_lua_block {
            ngx.req.set_uri("/dest_img", true)
        }
    }

    location = /dest_img {
        image_filter rotate 90;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.print("invalid image")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local res = ngx.location.capture("/jump_hf")

            local sock = ngx.socket.tcp()
            sock:settimeout(2000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("GET /jump_img HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Connection: close\r\n\r\n"))
            local resp = assert(sock:receive("*a"))
            assert(sock:close())

            ngx.sleep(0.08)
            ngx.say("cap_hf: ", res.status)
            ngx.say("main_img_415: ", resp:find("^HTTP/1%.1 415 ") ~= nil)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
cap_hf: 403
main_img_415: true
ghost: false
--- no_error_log
[error]
[alert]
[crit]
[emerg]



=== TEST 4: replacement response header_filter ngx.ctx is preserved in log_by_lua after filter_finalize
--- skip_eval: 6: $::SkipImageFilter
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /img_ctx {
        image_filter rotate 90;

        content_by_lua_block {
            ngx.ctx.status = 999
            ngx.print("invalid image")
            ngx.shared.state:set("img_phase", ngx.get_phase())
        }
        header_filter_by_lua_block {
            ngx.ctx.status = ngx.status
        }
        log_by_lua_block {
            ngx.shared.state:set("img_logged", ngx.ctx.status)
        }
    }

    location = /ims_ctx {
        content_by_lua_block {
            ngx.ctx.status = 999
            ngx.header["Last-Modified"] = ngx.http_time(ngx.time())
            ngx.send_headers()
            ngx.shared.state:set("ims_phase", ngx.get_phase())
        }
        header_filter_by_lua_block {
            ngx.ctx.status = ngx.status
        }
        log_by_lua_block {
            ngx.shared.state:set("ims_logged", ngx.ctx.status)
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(2000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("GET /img_ctx HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Connection: close\r\n\r\n"))
            local resp1 = assert(sock:receive("*a"))
            assert(sock:close())
            assert(resp1:find("^HTTP/1%.1 415 ") ~= nil)

            local sock2 = ngx.socket.tcp()
            sock2:settimeout(2000)
            assert(sock2:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock2:send("GET /ims_ctx HTTP/1.1\r\nHost: localhost\r\n"
                              .. "If-Unmodified-Since: Wed, 01 Jan 2020 07:28:00 GMT\r\n"
                              .. "Connection: close\r\n\r\n"))
            local resp2 = assert(sock2:receive("*a"))
            assert(sock2:close())
            assert(resp2:find("^HTTP/1%.1 412 ") ~= nil)

            ngx.sleep(0.01)
            ngx.say("img_phase: ", state:get("img_phase"))
            ngx.say("img_logged: ", state:get("img_logged"))
            ngx.say("ims_phase: ", state:get("ims_phase"))
            ngx.say("ims_logged: ", state:get("ims_logged"))
        }
    }
--- request
GET /t
--- response_body
img_phase: content
img_logged: 415
ims_phase: content
ims_logged: 412
--- no_error_log
unknown phase: 0
[alert]
[crit]
[emerg]



=== TEST 5: capture subrequest with non-redirect filter_finalize wakes parent and cleans up subrequest light threads
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /sub_hf {
        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.say("hello")
        }
        header_filter_by_lua_block {
            ngx.exit(403)
        }
    }

    location = /sub_resumed_hf {
        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.sleep(0.01)
            ngx.say("hello")
        }
        header_filter_by_lua_block {
            ngx.exit(403)
        }
    }

    location = /sub_rewrite_hf {
        rewrite_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.say("hello")
        }
        header_filter_by_lua_block {
            ngx.exit(401)
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local res1 = ngx.location.capture("/sub_hf")
            local res2 = ngx.location.capture("/sub_resumed_hf")
            local res3 = ngx.location.capture("/sub_rewrite_hf")

            ngx.sleep(0.08)
            ngx.say("sub_hf: ", res1.status)
            ngx.say("sub_resumed_hf: ", res2.status)
            ngx.say("sub_rewrite_hf: ", res3.status)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
sub_hf: 403
sub_resumed_hf: 403
sub_rewrite_hf: 401
ghost: false
--- no_error_log
[error]
[alert]
[crit]
[emerg]



=== TEST 6: filter_finalize redirect during last_buf flush in ngx.exit(200) and access_by_lua implicit EOF
--- skip_eval: 6: $::SkipImageFilter
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.06)
            ngx.status = 415
            ngx.print("clean last_buf 415")
        }
    }

    location = /img_exit {
        image_filter rotate 90;
        error_page 415 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.03)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.print("\xff\xd8\xff\xe0truncated-jpeg")
            ngx.exit(200)
        }
    }

    location = /img_access {
        image_filter rotate 90;
        error_page 415 /err_lua;

        access_by_lua_block {
            ngx.status = 200
            ngx.print("\xff\xd8\xff\xe0truncated-jpeg")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local cases = {
                "GET /img_exit HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                "GET /img_access HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                "GET /img_access HTTP/1.0\r\nHost: localhost\r\n\r\n",
            }

            for i, req in ipairs(cases) do
                local sock = ngx.socket.tcp()
                sock:settimeout(2000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send(req))
                local resp = assert(sock:receive("*a"))
                assert(sock:close())

                assert(resp:find("^HTTP/1%.[01] 415 ") ~= nil,
                       "bad status for case " .. i .. ": " .. tostring(resp))
                assert(resp:find("clean last_buf 415", 1, true) ~= nil,
                       "bad body for case " .. i .. ": " .. tostring(resp))
            end

            ngx.sleep(0.06)
            ngx.say("last_buf_redirects_ok: true")
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
last_buf_redirects_ok: true
ghost: false
--- no_error_log
[alert]
[crit]
[emerg]
attempt to set ngx.status



=== TEST 7: 400 bad chunk during ngx.req.read_body() aborts pending cosocket before named error_page
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /backend {
        content_by_lua_block {
            assert(ngx.shared.state:set("armed", true))
            ngx.sleep(0.04)
            ngx.print(string.rep("B", 16384))
        }
    }

    location = /err_upstream {
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 400
            ngx.print("named 400 proxy body")
        }
    }

    location @err_named {
        proxy_pass http://127.0.0.1:$server_port/err_upstream;
    }

    location = /upload {
        client_max_body_size 1k;
        lua_socket_buffer_size 1k;
        error_page 400 413 @err_named;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.001)
                local s = ngx.socket.tcp()
                s:settimeout(2000)
                assert(s:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(s:send("GET /backend HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                s:receive("*a")
                ngx.shared.state:set("ghost", true)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Transfer-Encoding: chunked\r\n"
                             .. "Connection: close\r\n\r\n"))

            local deadline = ngx.now() + 2
            while not state:get("armed") do
                assert(ngx.now() < deadline, "cosocket did not arm")
                ngx.sleep(0.001)
            end

            assert(sock:send("ZZZZ\r\n"))
            local resp, err = sock:receive("*a")
            assert(resp, err)
            assert(sock:close())

            ngx.say("status_400: ", resp:find("^HTTP/1%.1 400 ") ~= nil)
            ngx.say("body_ok: ", resp:find("named 400 proxy body", 1, true) ~= nil)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
status_400: true
body_ok: true
ghost: false
--- error_log
client sent invalid chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 8: 413 during ngx.req.read_body() does not leak light thread into Lua error_page ctx
--- skip_eval: 7: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.06)
            ngx.status = 413
            ngx.print("clean lua error page")
        }
    }

    location = /upload {
        client_max_body_size 1k;
        error_page 400 413 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                assert(ngx.shared.state:set("armed", true))
                ngx.sleep(0.02)
                ngx.shared.state:set("ghost", true)
                ngx.print("CORRUPTED_BY_OLD_UTHREAD:")
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            for i = 1, 3 do
                state:delete("armed")

                local sock = ngx.socket.tcp()
                sock:settimeout(3000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                                 .. "Transfer-Encoding: chunked\r\n"
                                 .. "Connection: close\r\n\r\n"))

                local deadline = ngx.now() + 2
                while not state:get("armed") do
                    assert(ngx.now() < deadline, "uthread did not arm")
                    ngx.sleep(0.001)
                end

                assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
                local resp, err = sock:receive("*a")
                assert(resp, err)
                assert(sock:close())

                assert(resp:find("^HTTP/1%.1 413 ") ~= nil, "bad status on iter " .. i)
                assert(resp:find("CORRUPTED_BY_OLD_UTHREAD", 1, true) == nil,
                       "corrupted body on iter " .. i)
                assert(resp:find("clean lua error page", 1, true) ~= nil,
                       "missing body on iter " .. i)
            end

            ngx.say("all_clean: true")
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
all_clean: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]
attempt to set ngx.status



=== TEST 9: cosocket connect completing during read_body empty write handler still cleans up on 413
--- skip_eval: 7: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 413
            ngx.print("clean lua error page")
        }
    }

    location = /upload {
        client_max_body_size 1k;
        error_page 413 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.04)
                ngx.shared.state:set("ghost", true)
                ngx.print("BYPASSED_CLEANUP:")
            end)

            -- Connect immediately without sleeping first so connect completes
            -- while read_body holds r->write_event_handler = empty_handler,
            -- leaving ctx->cur_co_ctx pointing at a SUSPENDED coroutine.
            ngx.thread.spawn(function()
                local s = ngx.socket.tcp()
                s:connect("127.0.0.1", tonumber(ngx.var.server_port))
            end)

            assert(ngx.shared.state:set("armed", true))
            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Transfer-Encoding: chunked\r\n"
                             .. "Connection: close\r\n\r\n"))

            local deadline = ngx.now() + 2
            while not state:get("armed") do
                assert(ngx.now() < deadline, "did not arm")
                ngx.sleep(0.001)
            end

            ngx.sleep(0.01)

            assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
            local resp = assert(sock:receive("*a"))
            assert(sock:close())

            ngx.say("status_413: ", resp:find("^HTTP/1%.1 413 ") ~= nil)
            ngx.say("clean_body: ",
                    resp:find("BYPASSED_CLEANUP", 1, true) == nil
                    and resp:find("clean lua error page", 1, true) ~= nil)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
status_413: true
clean_body: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]
attempt to set ngx.status



=== TEST 10: filter_finalize redirect and non-redirect during ngx.eof() clean up pending light threads
--- skip_eval: 6: $::SkipImageFilter
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 415
            ngx.print("clean 415 error page")
        }
    }

    location = /img_return {
        image_filter rotate 90;
        error_page 415 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.03)
                ngx.shared.state:set("ghost", true)
                ngx.print("FILTER_FINALIZE_LEAK:")
            end)

            ngx.print("not-a-valid-image")
            ngx.eof()
        }
    }

    location = /img_assert {
        image_filter rotate 90;
        error_page 415 /err_lua;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.03)
                ngx.shared.state:set("ghost", true)
                ngx.print("FILTER_FINALIZE_ASSERT_LEAK:")
            end)

            ngx.print("not-a-valid-image")
            assert(ngx.eof())
        }
    }

    location = /img_no_errpage {
        image_filter rotate 90;
        sendfile_max_chunk 32;

        content_by_lua_block {
            ngx.thread.spawn(function()
                ngx.sleep(0.05)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.print("not-a-valid-image")
            ngx.eof()
        }
    }

    location = /img_access_no_errpage {
        image_filter rotate 90;
        sendfile_max_chunk 32;

        access_by_lua_block {
            ngx.status = 200
            ngx.print("\xff\xd8\xff\xe0truncated-jpeg")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            for _, uri in ipairs({ "/img_return", "/img_assert" }) do
                local sock = ngx.socket.tcp()
                sock:settimeout(2000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send("GET " .. uri .. " HTTP/1.1\r\nHost: localhost\r\n"
                                 .. "Connection: close\r\n\r\n"))

                local resp = assert(sock:receive("*a"))
                assert(sock:close())

                assert(resp:find("^HTTP/1%.1 415 ") ~= nil, "bad status for " .. uri)
                assert(resp:find("FILTER_FINALIZE", 1, true) == nil
                       and resp:find("clean 415 error page", 1, true) ~= nil,
                       "bad body for " .. uri .. ": " .. tostring(resp))
            end

            for _, req in ipairs({
                "GET /img_no_errpage HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
                "GET /img_access_no_errpage HTTP/1.0\r\nHost: localhost\r\n\r\n",
            }) do
                local sock = ngx.socket.tcp()
                sock:settimeout(2000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send(req))
                local resp = assert(sock:receive("*a"))
                assert(sock:close())
                assert(resp:find("^HTTP/1%.[01] 415 ") ~= nil
                       and resp:find("</html>", 1, true) ~= nil,
                       "truncated 415 response: " .. tostring(resp))
            end

            ngx.sleep(0.08)
            ngx.say("filter_finalize_ok: true")
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
filter_finalize_ok: true
ghost: false
--- no_error_log
[alert]
[crit]
[emerg]
attempt to set ngx.status



=== TEST 11: 413 without error_page aborts pending light thread before lingering_close and preserves ngx.ctx
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /upload {
        client_max_body_size 1k;

        content_by_lua_block {
            ngx.ctx.tag = "preserved"
            ngx.thread.spawn(function()
                assert(ngx.shared.state:set("armed", true))
                ngx.sleep(0.04)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }

        header_filter_by_lua_block {
            ngx.shared.state:set("hf_ctx", ngx.ctx.tag)
        }

        log_by_lua_block {
            ngx.shared.state:set("log_ctx", ngx.ctx.tag)
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Transfer-Encoding: chunked\r\n\r\n"))

            local deadline = ngx.now() + 2
            while not state:get("armed") do
                assert(ngx.now() < deadline, "uthread did not arm")
                ngx.sleep(0.001)
            end

            assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
            local status_line = assert(sock:receive())
            -- Hold client socket open across the spawned thread's 40ms sleep
            -- while nginx is in lingering_close.
            ngx.sleep(0.08)
            assert(sock:close())

            deadline = ngx.now() + 2
            while not state:get("log_ctx") do
                assert(ngx.now() < deadline, "log_by_lua did not run")
                ngx.sleep(0.001)
            end

            ngx.say("status_413: ", status_line:find("^HTTP/1%.1 413 ") ~= nil)
            ngx.say("ghost: ", state:get("ghost") or false)
            ngx.say("hf_ctx: ", state:get("hf_ctx"))
            ngx.say("log_ctx: ", state:get("log_ctx"))
        }
    }
--- request
GET /t
--- response_body
status_413: true
ghost: false
hf_ctx: preserved
log_ctx: preserved
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 12: 413 during ngx.req.read_body() with pending ngx.location.capture subrequest and error_page
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /slow_sub_upstream {
        content_by_lua_block {
            assert(ngx.shared.state:set("armed", true))
            ngx.sleep(tonumber(ngx.var.arg_d) or 0.03)
            ngx.print("subreq_done")
        }
    }

    location = /slow_sub {
        internal;
        proxy_pass http://127.0.0.1:$server_port/slow_sub_upstream?$args;
    }

    location = /err_proxy_up {
        content_by_lua_block {
            ngx.sleep(0.06)
            ngx.status = 413
            ngx.print("proxy_err_ok")
        }
    }

    location = /err_proxy {
        internal;
        proxy_pass http://127.0.0.1:$server_port/err_proxy_up;
    }

    location = /err_lua {
        internal;
        content_by_lua_block {
            ngx.sleep(0.06)
            ngx.status = 413
            ngx.print("lua_err_ok")
        }
    }

    location = /upload_proxy_err {
        client_max_body_size 1k;
        error_page 413 /err_proxy;

        content_by_lua_block {
            local d = ngx.var.arg_d or "0.03"
            ngx.thread.spawn(function()
                ngx.location.capture("/slow_sub?d=" .. d)
                ngx.shared.state:set("ghost", true)
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /upload_lua_err {
        client_max_body_size 1k;
        error_page 413 /err_lua;

        content_by_lua_block {
            local d = ngx.var.arg_d or "0.03"
            ngx.thread.spawn(function()
                ngx.location.capture("/slow_sub?d=" .. d)
                ngx.shared.state:set("ghost", true)
                ngx.print("LEAKED_SUBREQ_UTHREAD:")
            end)

            ngx.req.read_body()
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local cases = {
                { uri = "/upload_proxy_err?d=0.02", expect = "proxy_err_ok" },
                { uri = "/upload_proxy_err?d=0.10", expect = "proxy_err_ok" },
                { uri = "/upload_lua_err?d=0.02",   expect = "lua_err_ok" },
                { uri = "/upload_lua_err?d=0.10",   expect = "lua_err_ok" },
            }

            for idx, tc in ipairs(cases) do
                state:delete("armed")

                local sock = ngx.socket.tcp()
                sock:settimeout(3000)
                assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(sock:send("POST " .. tc.uri .. " HTTP/1.1\r\nHost: localhost\r\n"
                                 .. "Transfer-Encoding: chunked\r\n"
                                 .. "Connection: close\r\n\r\n"))

                local deadline = ngx.now() + 2
                while not state:get("armed") do
                    assert(ngx.now() < deadline, "subreq did not arm on case " .. idx)
                    ngx.sleep(0.001)
                end

                assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
                local resp, err = sock:receive("*a")
                assert(resp, "case " .. idx .. " err: " .. tostring(err))
                assert(sock:close())

                assert(resp:find("^HTTP/1%.1 413 ") ~= nil, "bad status on case " .. idx)
                assert(resp:find("LEAKED_SUBREQ_UTHREAD", 1, true) == nil,
                       "leaked uthread on case " .. idx)
                assert(resp:find(tc.expect, 1, true) ~= nil,
                       "missing body on case " .. idx .. ": " .. resp)
            end

            -- Let any longer background subrequests (d=0.10) complete cleanly.
            ngx.sleep(0.08)

            ngx.say("subreq_cases_ok: true")
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
subreq_cases_ok: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 13: 413 in access_by_lua ngx.req.read_body() cleans up semaphore waiter and cosocket before error_page
--- skip_eval: 6: $ENV{TEST_NGINX_USE_HTTP2} || $ENV{TEST_NGINX_USE_HTTP3}
--- http_config
    lua_package_path "../lua-resty-core/lib/?.lua;../lua-resty-lrucache/lib/?.lua;;";
    lua_shared_dict state 1m;
    init_worker_by_lua_block {
        local semaphore = require "ngx.semaphore"
        _G.test_sema = semaphore.new(0)
    }
--- config
    location = /backend {
        content_by_lua_block {
            assert(ngx.shared.state:set("sock_armed", true))
            ngx.sleep(0.04)
            ngx.print(string.rep("C", 16384))
        }
    }

    location = /err_static {
        internal;
        echo -n "access_413_handled";
    }

    location = /upload {
        client_max_body_size 1k;
        lua_socket_buffer_size 1k;
        error_page 413 /err_static;

        access_by_lua_block {
            ngx.thread.spawn(function()
                assert(ngx.shared.state:set("sema_armed", true))
                local ok = _G.test_sema:wait(5)
                if ok then
                    ngx.shared.state:set("sema_stolen", true)
                end
            end)

            ngx.thread.spawn(function()
                ngx.sleep(0.001)
                local s = ngx.socket.tcp()
                s:settimeout(2000)
                assert(s:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(s:send("GET /backend HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                s:receive("*a")
                ngx.shared.state:set("ghost", true)
            end)

            ngx.req.read_body()
        }

        content_by_lua_block {
            ngx.say("ok")
        }
    }

    location = /t {
        content_by_lua_block {
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", tonumber(ngx.var.server_port)))
            assert(sock:send("POST /upload HTTP/1.1\r\nHost: localhost\r\n"
                             .. "Transfer-Encoding: chunked\r\n"
                             .. "Connection: close\r\n\r\n"))

            local deadline = ngx.now() + 2
            while not (state:get("sema_armed") and state:get("sock_armed")) do
                assert(ngx.now() < deadline, "access uthreads did not arm")
                ngx.sleep(0.001)
            end

            assert(sock:send("800\r\n" .. string.rep("A", 0x800) .. "\r\n"))
            local resp = assert(sock:receive("*a"))
            assert(sock:close())

            -- Post 1 token to _G.test_sema and verify the aborted request's
            -- waiter was removed and did not steal it.
            _G.test_sema:post(1)
            ngx.sleep(0.06)
            local got_token = _G.test_sema:wait(0)

            ngx.say("status_413: ", resp:find("^HTTP/1%.1 413 ") ~= nil)
            ngx.say("body_ok: ", resp:find("access_413_handled", 1, true) ~= nil)
            ngx.say("sema_stolen: ", state:get("sema_stolen") or false)
            ngx.say("got_token: ", got_token == true)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
status_413: true
body_ok: true
sema_stolen: false
got_token: true
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]



=== TEST 14: normal small body with concurrent cosocket light thread and error_page succeeds
--- http_config
    lua_shared_dict state 1m;
--- config
    location = /backend {
        content_by_lua_block {
            ngx.sleep(0.02)
            ngx.print("backend_ok")
        }
    }

    location = /err_proxy {
        internal;
        return 500 "should_not_reach";
    }

    location = /upload {
        client_max_body_size 1k;
        error_page 400 413 /err_proxy;

        content_by_lua_block {
            local th = ngx.thread.spawn(function()
                ngx.sleep(0.001)
                local s = ngx.socket.tcp()
                s:settimeout(2000)
                assert(s:connect("127.0.0.1", tonumber(ngx.var.server_port)))
                assert(s:send("GET /backend HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                local data = assert(s:receive("*a"))
                assert(s:close())
                return data:match("\r\n\r\n(.*)$")
            end)

            ngx.req.read_body()
            local ok, res = ngx.thread.wait(th)
            assert(ok)
            ngx.say("body=", ngx.req.get_body_data(), " sub=", res)
        }
    }
--- request
POST /upload
hello
--- response_body
body=hello sub=backend_ok
--- no_error_log
[error]
[alert]
[crit]
[emerg]



=== TEST 15: HTTP/2 DATA frame 413 during ngx.req.read_body() aborts pending cosocket before non-Lua error_page
--- skip_eval: 6: $::SkipH2
--- http_config
    lua_shared_dict state 1m;

    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1;
        http2 on;

        location = /err_proxy {
            internal;
            proxy_pass http://127.0.0.1:$TEST_NGINX_SERVER_PORT/err_upstream;
        }

        location = /upload {
            client_max_body_size 1k;
            lua_socket_buffer_size 1k;
            error_page 413 /err_proxy;

            content_by_lua_block {
                local port = $TEST_NGINX_SERVER_PORT
                ngx.thread.spawn(function()
                    ngx.sleep(0.001)
                    local s = ngx.socket.tcp()
                    s:settimeout(2000)
                    assert(s:connect("127.0.0.1", port))
                    assert(s:send("GET /backend HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                    s:receive("*a")
                    ngx.shared.state:set("ghost", true)
                end)

                ngx.req.read_body()
                ngx.say("ok")
            }
        }
    }
--- config
    location = /backend {
        content_by_lua_block {
            assert(ngx.shared.state:set("armed", true))
            ngx.sleep(0.04)
            ngx.print(string.rep("B", 16384))
        }
    }

    location = /err_upstream {
        content_by_lua_block {
            ngx.sleep(0.08)
            ngx.status = 413
            ngx.print("h2_custom_413_proxy")
        }
    }

    location = /t {
        content_by_lua_block {
            local bit = require "bit"
            local state = ngx.shared.state
            state:flush_all()

            local sock = ngx.socket.tcp()
            sock:settimeout(3000)
            assert(sock:connect("127.0.0.1", $TEST_NGINX_RAND_PORT_1))

            -- HTTP/2 preface + empty SETTINGS + HEADERS (POST /upload, no END_STREAM)
            local preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
            local settings = "\0\0\0\4\0\0\0\0\0"
            local hpack = "\131\134\4\7/upload\1\9localhost"
            local headers_frame = string.char(0, 0, #hpack, 1, 4, 0, 0, 0, 1)
                                  .. hpack
            assert(sock:send(preface .. settings .. headers_frame))

            local deadline = ngx.now() + 2
            while not state:get("armed") do
                assert(ngx.now() < deadline, "cosocket did not arm")
                ngx.sleep(0.001)
            end

            -- Send 2048-byte DATA frame on stream 1 (> client_max_body_size 1k)
            local data_frame = "\0\8\0\0\1\0\0\0\1" .. string.rep("A", 0x800)
            assert(sock:send(data_frame))

            local data_payload = ""
            while ngx.now() < deadline do
                local hdr, err = sock:receive(9)
                if not hdr then
                    break
                end

                local b1, b2, b3, ftype, flags = hdr:byte(1, 5)
                local flen = b1 * 65536 + b2 * 256 + b3
                local payload = flen > 0 and assert(sock:receive(flen)) or ""

                if ftype == 4 and bit.band(flags, 1) == 0 then
                    -- ACK server SETTINGS
                    sock:send("\0\0\0\4\1\0\0\0\0")
                elseif ftype == 0 then
                    data_payload = data_payload .. payload
                    if bit.band(flags, 1) ~= 0 then
                        break
                    end
                end
            end

            sock:close()
            ngx.say("h2_body: ", data_payload)
            ngx.say("ghost: ", state:get("ghost") or false)
        }
    }
--- request
GET /t
--- response_body
h2_body: h2_custom_413_proxy
ghost: false
--- error_log
client intended to send too large chunked body
--- no_error_log
[alert]
[crit]
[emerg]
