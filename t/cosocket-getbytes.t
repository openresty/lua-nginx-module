# vim:set ft= ts=4 sw=4 et fdm=marker:

use Test::Nginx::Socket::Lua;

repeat_each(1);
plan tests => repeat_each() * blocks() * 4;
run_tests();

__DATA__

=== TEST 1: count successful transport reads and writes through a partial read and close
--- config
    location = /t {
        content_by_lua_block {
            local ffi = require "ffi"
            local get_request = require("resty.core.base").get_request
            ffi.cdef[[
                int ngx_http_lua_ffi_socket_tcp_getbytes(ngx_http_request_t *r,
                    ngx_http_lua_socket_tcp_upstream_t *u, int64_t *bytes);
            ]]
            local getbytes = ffi.C.ngx_http_lua_ffi_socket_tcp_getbytes
            local s = ngx.socket.tcp()
            assert(s:connect("127.0.0.1", $TEST_NGINX_RAND_PORT_1))
            local u = s[1]
            assert(debug.getmetatable(u) == debug.getregistry().__tcp_upstream_userdata_mt)
            local bytes = ffi.new("int64_t[2]")
            local function show()
                assert(getbytes(get_request(), u, bytes) == 0)
                ngx.say(tonumber(bytes[0]), ":", tonumber(bytes[1]))
            end
            show()
            assert(s:send("ping"))
            local full, err, part = s:receive(8)
            assert(not full and err == "closed" and part == "pong")
            show()
            s:close()
            show()
        }
    }
--- request
GET /t
--- response_body
0:0
4:4
4:4
--- tcp_listen: $TEST_NGINX_RAND_PORT_1
--- tcp_query: ping
--- tcp_reply: pong
--- no_error_log
[error]
