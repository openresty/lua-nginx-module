# vim:set ft= ts=4 sw=4 et fdm=marker:

our $SkipReason;

BEGIN {
    if (!$ENV{TEST_NGINX_USE_HTTP3}) {
        $SkipReason = "HTTP/3 tests only run with TEST_NGINX_USE_HTTP3=1 (needs TEST_NGINX_HTTP3_CRT/KEY)";
    }
}

use Test::Nginx::Socket::Lua $SkipReason ? (skip_all => $SkipReason) : ();

repeat_each(2);

plan tests => repeat_each() * (blocks() * 3);

no_long_string();
run_tests();

__DATA__

=== TEST 1: HTTP/3: decoded header block with pseudo-headers (any pseudo-header order)
--- config
    location /t {
        content_by_lua_block {
            ngx.print(ngx.req.raw_header())
        }
    }
--- request
GET /t
--- more_headers
Foo: bar
Foo: baz
--- response_body_like chomp
^(?:(?::method: GET|:scheme: https|:authority: localhost(?::\d+)?|:path: /t)\r\n){4}foo: bar\r\nfoo: baz\r\n\r\n$
--- no_error_log
[error]



=== TEST 2: HTTP/3: no request line drops the pseudo-headers
--- config
    location /t {
        content_by_lua_block {
            ngx.print(ngx.req.raw_header(true))
        }
    }
--- request
GET /t
--- more_headers
Foo: bar
Foo: baz
--- response_body eval
qq{foo: bar\r
foo: baz\r
\r
}
--- no_error_log
[error]



=== TEST 3: HTTP/3: the block is what the client sent, regardless of set_header/clear_header
--- config
    location /t {
        content_by_lua_block {
            ngx.req.clear_header("Foo")
            ngx.req.set_header("Bar", "baz")
            ngx.print(ngx.req.raw_header(true))
            ngx.print(ngx.req.raw_header(true))
        }
    }
--- request
GET /t
--- more_headers
Foo: bar
--- response_body eval
qq{foo: bar\r
\r
foo: bar\r
\r
}
--- no_error_log
[error]



=== TEST 4: HTTP/3: subrequests see the main request's header block
--- config
    location /t {
        content_by_lua_block {
            local res = ngx.location.capture("/sub")
            ngx.print(res.body)
        }
    }

    location /sub {
        content_by_lua_block {
            ngx.print(ngx.req.raw_header(true))
        }
    }
--- request
GET /t
--- more_headers
Foo: bar
--- response_body eval
qq{foo: bar\r
\r
}
--- no_error_log
[error]



=== TEST 5: HTTP/3: cookie fields stay split and in place as the client sent them
--- config
    location /t {
        content_by_lua_block {
            ngx.print(ngx.req.raw_header(true))
        }
    }
--- request
GET /t
--- more_headers
Cookie: a=1
Foo: bar
Cookie: b=2
--- response_body eval
qq{cookie: a=1\r
foo: bar\r
cookie: b=2\r
\r
}
--- no_error_log
[error]
