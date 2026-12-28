# vim:set ft= ts=4 sw=4 et:

use Test::Nginx::Socket::Lua;

repeat_each(1);
plan tests => repeat_each() * blocks() * 3;
no_long_string();

our $Backend = <<'_EOC_';
    init_by_lua_block {
        function connection_id(opts)
            local res = ngx.location.capture("/proxy", opts)
            assert(res.status == ngx.HTTP_OK,
                   "backend returned HTTP " .. res.status)
            assert(ngx.re.find(res.body, [[\A[0-9]+\z]], "jo"),
                   "invalid backend connection ID: " .. res.body)

            return res.body
        end
    }

    server {
        listen 127.0.0.1:$TEST_NGINX_RAND_PORT_1;
        keepalive_timeout 120s;
        location = /conn {
            return 200 "$connection";
        }
    }
_EOC_

our $Proxy = <<'_EOC_';
    location = /proxy {
        internal;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_pass http://backend/conn;
    }
_EOC_

add_block_preprocessor(sub {
    my $block = shift;
    $block->set_value("http_config", $block->http_upstream . $Backend);
    $block->set_value("config", $block->config . $Proxy);
    $block->set_value("request", "GET /t");
    $block->set_value("no_error_log", "[error]");
});

run_tests();

__DATA__

=== TEST 1: Lua idle timeout works without explicit native keepalive configuration
--- http_upstream
    upstream backend {
        server 0.0.0.1;
        balancer_by_lua_block {
            local b = require "ngx.balancer"
            assert(b.set_current_peer("127.0.0.1", $TEST_NGINX_RAND_PORT_1,
                                      "example.org"))
            assert(b.enable_keepalive(0.2, 100))
        }
    }
--- config
    location = /t {
        content_by_lua_block {
            local first = connection_id()
            local second = connection_id()
            ngx.say("within timeout reused: ", first == second)
            ngx.sleep(0.5)
            local third = connection_id()
            ngx.say("after timeout reused: ", second == third)
        }
    }
--- response_body
within timeout reused: true
after timeout reused: false



=== TEST 2: Lua request limit is respected without native keepalive configuration
--- http_upstream
    upstream backend {
        server 0.0.0.1;
        balancer_by_lua_block {
            local b = require "ngx.balancer"
            assert(b.set_current_peer("127.0.0.1", $TEST_NGINX_RAND_PORT_1))
            assert(b.enable_keepalive(60, 2))
        }
    }
--- config
    location = /t {
        content_by_lua_block {
            local first = connection_id()
            local second = connection_id()
            local third = connection_id()
            ngx.say("first two reused: ", first == second)
            ngx.say("limit closed connection: ", second ~= third)
        }
    }
--- response_body
first two reused: true
limit closed connection: true



=== TEST 3: a Lua balancer does not implicitly enable a native connection pool
--- http_upstream
    upstream backend {
        server 0.0.0.1;
        balancer_by_lua_block {
            assert(require("ngx.balancer").set_current_peer(
                "127.0.0.1", $TEST_NGINX_RAND_PORT_1))
        }
    }
--- config
    location = /t {
        content_by_lua_block {
            local first = connection_id()
            local second = connection_id()
            ngx.say("implicit cache absent: ", first ~= second)
        }
    }
--- response_body
implicit cache absent: true



=== TEST 4: default native keepalive remains enabled for an ordinary upstream
--- skip_nginx: 3: < 1.29.7
--- http_upstream
    upstream backend {
        server 127.0.0.1:$TEST_NGINX_RAND_PORT_1;
    }
--- config
    location = /t {
        content_by_lua_block {
            local first = connection_id()
            local second = connection_id()
            ngx.say("native default reused: ", first == second)
        }
    }
--- response_body
native default reused: true



=== TEST 5: explicit native keepalive still controls a Lua upstream
--- http_upstream
    upstream backend {
        server 0.0.0.1;
        balancer_by_lua_block {
            local b = require "ngx.balancer"
            assert(b.set_current_peer("127.0.0.1", $TEST_NGINX_RAND_PORT_1))
            assert(b.enable_keepalive(0.2, 100))
        }
        keepalive 32;
        keepalive_timeout 3s;
    }
--- config
    location = /t {
        content_by_lua_block {
            local first = connection_id()
            ngx.sleep(0.5)
            local second = connection_id()
            ngx.say("explicit native reused: ", first == second)
        }
    }
--- response_body
explicit native reused: true



=== TEST 6: Lua host-specific connection pools remain separate
--- http_upstream
    upstream backend {
        server 0.0.0.1;
        balancer_by_lua_block {
            local b = require "ngx.balancer"
            assert(b.set_current_peer("127.0.0.1", $TEST_NGINX_RAND_PORT_1,
                                      ngx.var.arg_pool))
            assert(b.enable_keepalive(60, 100))
        }
    }
--- config
    location = /t {
        content_by_lua_block {
            local a1 = connection_id({ args = "pool=a" })
            local b = connection_id({ args = "pool=b" })
            local a2 = connection_id({ args = "pool=a" })
            ngx.say("pool a reused: ", a1 == a2)
            ngx.say("pools distinct: ", a1 ~= b)
        }
    }
--- response_body
pool a reused: true
pools distinct: true
