# vim:set ft= ts=4 sw=4 et fdm=marker:
#
# Test for HTTP/2 subrequest wakeup issue when parent request times out
# Bug: When an HTTP/2 parent request times out while waiting for a subrequest,
# the parent's error_wakeup() could incorrectly try to wake up the still-running
# subrequest, causing undefined behavior.
#
# curl_options is a single argument, so use -m0.9 for the 0.9s timeout.
# Leave time after the client exits for the 1.5s subrequests to finish.

use Test::Nginx::Socket::Lua;
use Cwd qw(abs_path realpath);
use File::Basename;

log_level('info');

repeat_each(2);

plan tests => repeat_each() * (blocks() * 9 + 9);

#no_diff();
no_long_string();
run_tests();

__DATA__

=== TEST 1: HTTP/2 parent request timeout during subrequest sleep
--- config
    location /delay {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Parent request started, issuing subrequest")
            local res = ngx.location.capture("/sub_delay")
            ngx.log(ngx.INFO, "Parent request finished, got response from subrequest")
            ngx.say("parent: ", res.body)
        }
    }

    location /sub_delay {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Subrequest started")
            ngx.sleep(1.5)
            ngx.log(ngx.INFO, "Subrequest woke up")
            ngx.say("subreq completed")
        }
    }
--- http2
--- request
GET /delay
--- curl_options: -m0.9
--- timeout: 1
--- abort
--- wait: 0.9
--- ignore_response
--- curl_error: (28) Operation timed out
--- error_log
Parent request started, issuing subrequest
Subrequest started
client prematurely closed connection
Subrequest woke up
Parent request finished, got response from subrequest
--- no_error_log
[alert]
[crit]
[emerg]
[error]
--- no_shutdown_error_log
[alert]
[crit]
[emerg]
[error]



=== TEST 2: HTTP/2 nested subrequests with parent timeout
--- config
    location /outer {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Outer request started")
            local res = ngx.location.capture("/middle")
            ngx.log(ngx.INFO, "Outer request completed")
            ngx.say("outer: ", res.body)
        }
    }

    location /middle {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Middle subrequest started")
            local res = ngx.location.capture("/inner")
            ngx.log(ngx.INFO, "Middle subrequest completed")
            ngx.say("middle: ", res.body)
        }
    }

    location /inner {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Inner subrequest started")
            ngx.sleep(1.5)
            ngx.log(ngx.INFO, "Inner subrequest woke up")
            ngx.say("inner done")
        }
    }
--- http2
--- request
GET /outer
--- curl_options: -m0.9
--- timeout: 1
--- abort
--- wait: 0.9
--- ignore_response
--- curl_error: (28) Operation timed out
--- error_log
Outer request started
Middle subrequest started
Inner subrequest started
client prematurely closed connection
Inner subrequest woke up
Middle subrequest completed
Outer request completed
--- no_error_log
[alert]
[crit]
[emerg]
[error]
--- no_shutdown_error_log
[alert]
[crit]
[emerg]
[error]



=== TEST 3: HTTP/2 parallel subrequests with parent timeout
--- config
    location /parallel {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Starting parallel subrequests")
            local res1, res2 = ngx.location.capture_multi({
                {"/slow1"},
                {"/slow2"}
            })
            ngx.log(ngx.INFO, "Parallel subrequests completed")
            ngx.say("parallel done: ", res1.body, ", ", res2.body)
        }
    }

    location /slow1 {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Subrequest slow1 started")
            ngx.sleep(1.5)
            ngx.log(ngx.INFO, "Subrequest slow1 finished")
            ngx.say("slow1 done")
        }
    }

    location /slow2 {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Subrequest slow2 started")
            ngx.sleep(1.5)
            ngx.log(ngx.INFO, "Subrequest slow2 finished")
            ngx.say("slow2 done")
        }
    }

--- http2
--- request
GET /parallel
--- curl_options: -m0.9
--- timeout: 1
--- abort
--- wait: 0.9
--- ignore_response
--- curl_error: (28) Operation timed out
--- error_log
Starting parallel subrequests
Subrequest slow1 started
Subrequest slow2 started
client prematurely closed connection
Subrequest slow1 finished
Subrequest slow2 finished
Parallel subrequests completed
--- no_error_log
[alert]
[crit]
[emerg]
[error]
--- no_shutdown_error_log
[alert]
[crit]
[emerg]
[error]



=== TEST 4: HTTP/2 short subrequest completes before timeout
--- config
    location /fast {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Fast parent started")
            local res = ngx.location.capture("/fast_sub")
            ngx.log(ngx.INFO, "Fast parent completed")
            ngx.print("result: ", res.body)
        }
    }

    location /fast_sub {
        content_by_lua_block {
            ngx.log(ngx.INFO, "Fast subrequest, sleeping 0.1s")
            ngx.sleep(0.1)
            ngx.log(ngx.INFO, "Fast subrequest finished")
            ngx.print("fast done")
        }
    }

--- http2
--- request
GET /fast
--- response_body chomp
result: fast done
--- error_log
Fast parent started
Fast subrequest, sleeping 0.1s
Fast subrequest finished
Fast parent completed
--- no_error_log
[alert]
[crit]
