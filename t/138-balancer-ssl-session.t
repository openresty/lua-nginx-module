# vim:set ft= ts=4 sw=4 et fdm=marker:

use Test::Nginx::Socket::Lua;
use Cwd qw(abs_path);

our $cert = abs_path('t/cert/test.crt');
our $key = abs_path('t/cert/test.key');
our $backend = server_root() . '/origin.sock';
our $servers = qq{
    upstream dynamic {
        server 0.0.0.1:1;
        balancer_ssl_session_cache 2;
        balancer_by_lua_block {
            assert(require("ngx.balancer").set_current_peer("unix:$backend"))
        }
    }
    server {
        listen unix:$backend ssl;
        ssl_certificate $cert;
        ssl_certificate_key $key;
        ssl_session_cache shared:ORIGIN:1m;
        ssl_protocols TLSv1.2 TLSv1.3;
        return 200 \$ssl_session_reused;
    }
};

our $locations = q{
    proxy_ssl_server_name on;
    proxy_ssl_name origin.test;
    proxy_http_version 1.0;
    proxy_set_header Connection close;

    location = /a { proxy_pass https://dynamic; }
    location = /b { proxy_pass https://dynamic; }
    location = /c {
        proxy_ssl_ciphers DEFAULT;
        proxy_pass https://dynamic;
    }
    location = /t {
        content_by_lua_block {
            for _, path in ipairs({"/a", "/b", "/c", "/a", "/c"}) do
                local res = ngx.location.capture(path)
                assert(res.status == 200, res.status)
                ngx.print(res.body)
            end
        }
    }
};

repeat_each(1);
plan tests => repeat_each() * blocks() * 3;
no_long_string();
run_tests();

__DATA__

=== TEST 1: TLSv1.2 resumes matching sessions and evicts the least recently used
--- http_config eval: $::servers
--- config
    location = /p {
        internal;
        proxy_ssl_protocols TLSv1.2;
        proxy_ssl_server_name on;
        proxy_ssl_name $arg_name;
        proxy_http_version 1.0;
        proxy_set_header Connection close;
        proxy_pass https://dynamic;
    }
    location = /t {
        content_by_lua_block {
            for _, name in ipairs({"a.test", "a.test", "b.test", "a.test", "c.test", "b.test"}) do
                local r = ngx.location.capture("/p", { args = { name = name } })
                assert(r.status == 200, r.status)
                ngx.print(r.body)
            end
        }
    }
--- request
GET /t
--- response_body chomp
.r.r..
--- no_error_log
[error]


=== TEST 2: TLSv1.3 resumes matching sessions and evicts the least recently used
--- http_config eval: $::servers
--- config
    location = /p {
        internal;
        proxy_ssl_protocols TLSv1.3;
        proxy_ssl_server_name on;
        proxy_ssl_name $arg_name;
        proxy_http_version 1.0;
        proxy_set_header Connection close;
        proxy_pass https://dynamic;
    }
    location = /t {
        content_by_lua_block {
            for _, name in ipairs({"a.test", "a.test", "b.test", "a.test", "c.test", "b.test"}) do
                local r = ngx.location.capture("/p", { args = { name = name } })
                assert(r.status == 200, r.status)
                ngx.print(r.body)
            end
        }
    }
--- request
GET /t
--- response_body chomp
.r.r..
--- no_error_log
[error]


=== TEST 3: capacity zero disables session reuse
--- http_config eval
(my $config = $::servers) =~ s/balancer_ssl_session_cache 2;/balancer_ssl_session_cache 0;/;
$config
--- config
    location = /p {
        internal;
        proxy_ssl_protocols TLSv1.2;
        proxy_ssl_server_name on;
        proxy_ssl_name $arg_name;
        proxy_http_version 1.0;
        proxy_set_header Connection close;
        proxy_pass https://dynamic;
    }
    location = /t {
        content_by_lua_block {
            for _, name in ipairs({"a.test", "a.test", "b.test", "a.test", "c.test", "b.test"}) do
                local r = ngx.location.capture("/p", { args = { name = name } })
                assert(r.status == 200, r.status)
                ngx.print(r.body)
            end
        }
    }
--- request
GET /t
--- response_body chomp
......
--- no_error_log
[error]


=== TEST 4: TLSv1.2 shares sessions only across locations with the same TLS context
--- http_config eval: $::servers
--- config eval: "proxy_ssl_protocols TLSv1.2;" . $::locations
--- request
GET /t
--- response_body chomp
.r.rr
--- no_error_log
[error]


=== TEST 5: TLSv1.3 shares sessions only across locations with the same TLS context
--- http_config eval: $::servers
--- config eval: "proxy_ssl_protocols TLSv1.3;" . $::locations
--- request
GET /t
--- response_body chomp
.r.rr
--- no_error_log
[error]
