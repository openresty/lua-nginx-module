#include "ngx_http_lua_util.h"


#define NGX_HTTP_LUA_RESOLVER_MAX_NAME  254


typedef struct {
    u_char                          *buf;
    size_t                          *len;
    ngx_int_t                        rc;
} ngx_http_lua_resolver_result_t;


typedef struct {
    ngx_http_request_t               *request;
    ngx_http_lua_co_ctx_t            *coctx;
    ngx_http_lua_resolver_result_t   *result;
    ngx_event_t                       cancel_event;
    unsigned                          ipv4:1;
    unsigned                          ipv6:1;
} ngx_http_lua_resolver_ctx_t;


static ngx_flag_t ngx_http_lua_resolver_is_literal(const u_char *hostname,
    size_t len);
static void ngx_http_lua_resolver_handler(ngx_resolver_ctx_t *rctx);
static void ngx_http_lua_resolver_cleanup(void *data);
static void ngx_http_lua_resolver_cancel(ngx_event_t *ev);


int
ngx_http_lua_ffi_resolver_resolve(ngx_http_request_t *r, const u_char *hostname,
    size_t hostname_len, int ipv4, int ipv6, u_char *buf, size_t *len)
{
    ngx_http_lua_ctx_t              *lctx;
    ngx_http_lua_co_ctx_t           *coctx;
    ngx_http_core_loc_conf_t        *clcf;
    ngx_resolver_ctx_t              *rctx;
    ngx_http_lua_resolver_ctx_t     *ctx;
    ngx_http_lua_resolver_result_t   result;

    if (r == NULL) {
        return NGX_HTTP_LUA_FFI_NO_REQ_CTX;
    }

    lctx = ngx_http_get_module_ctx(r, ngx_http_lua_module);
    if (lctx == NULL) {
        return NGX_HTTP_LUA_FFI_NO_REQ_CTX;
    }

    if (ngx_http_lua_ffi_check_context(lctx, NGX_HTTP_LUA_CONTEXT_YIELDABLE,
                                      buf, len)
        != NGX_OK)
    {
        return NGX_HTTP_LUA_FFI_BAD_CONTEXT;
    }

    coctx = lctx->cur_co_ctx;
    if (coctx == NULL) {
        return NGX_HTTP_LUA_FFI_NO_REQ_CTX;
    }

    if (hostname_len == 0 || hostname_len > NGX_HTTP_LUA_RESOLVER_MAX_NAME
        || memchr(hostname, '\0', hostname_len) != NULL)
    {
        *len = ngx_snprintf(buf, *len, "invalid hostname") - buf;
        return NGX_ERROR;
    }

    if (ngx_http_lua_resolver_is_literal(hostname, hostname_len)) {
        *len = ngx_snprintf(buf, *len, "%*s", hostname_len, hostname) - buf;
        return NGX_OK;
    }

    clcf = ngx_http_get_module_loc_conf(r, ngx_http_core_module);
    rctx = ngx_resolve_start(clcf->resolver, NULL);
    if (rctx == NGX_NO_RESOLVER) {
        *len = ngx_snprintf(buf, *len, "no resolver defined to resolve \"%*s\"",
                            hostname_len, hostname)
               - buf;
        return NGX_ERROR;
    }

    if (rctx == NULL) {
        *len = ngx_snprintf(buf, *len, "failed to start the resolver") - buf;
        return NGX_ERROR;
    }

    ctx = ngx_calloc(sizeof(ngx_http_lua_resolver_ctx_t) + hostname_len,
                     r->connection->log);
    if (ctx == NULL) {
        ngx_resolve_name_done(rctx);
        *len = ngx_snprintf(buf, *len, "no memory") - buf;
        return NGX_ERROR;
    }

    result.buf = buf;
    result.len = len;
    result.rc = NGX_AGAIN;

    ctx->request = r;
    ctx->coctx = coctx;
    ctx->result = &result;
    ctx->ipv4 = ipv4 != 0;
    ctx->ipv6 = ipv6 != 0;

    ctx->cancel_event.handler = ngx_http_lua_resolver_cancel;
    ctx->cancel_event.data = rctx;
    ctx->cancel_event.log = ngx_cycle->log;

    /* The core resolver lowercases the name in place and can keep it. */
    rctx->name.len = hostname_len;
    rctx->name.data = (u_char *) (ctx + 1);
    ngx_memcpy(rctx->name.data, hostname, hostname_len);

    rctx->handler = ngx_http_lua_resolver_handler;
    rctx->data = ctx;
    rctx->timeout = clcf->resolver_timeout;

    ngx_http_lua_cleanup_pending_operation(coctx);
    ngx_http_lua_set_co_ctx_cleanup(coctx, ngx_http_lua_resolver_cleanup, ctx);

    if (ngx_resolve_name(rctx) != NGX_OK) {
        *len = ngx_snprintf(buf, *len, "%*s could not be resolved",
                            hostname_len, hostname)
               - buf;
        result.rc = NGX_ERROR;
    }

    if (result.rc == NGX_AGAIN) {
        /* A pending callback must not use the caller's scratch buffers. */
        ctx->result = NULL;

        if (ctx->coctx == NULL) {
            ngx_post_event(&ctx->cancel_event, &ngx_posted_events);
        }

        return NGX_AGAIN;
    }

    if (ctx->coctx != NULL) {
        ngx_http_lua_set_co_ctx_cleanup(coctx, NULL, r);
    }

    ngx_free(ctx);
    return result.rc;
}


static ngx_flag_t
ngx_http_lua_resolver_parse_ipv4(const u_char *hostname, size_t len,
    in_addr_t *addr)
{
    size_t         n;
    const u_char  *p, *dot, *end;

    if (len < sizeof("0.0.0.0") - 1 || len > sizeof("255.255.255.255") - 1) {
        return 0;
    }

    *addr = ngx_inet_addr((u_char *) hostname, len);
    if (*addr == INADDR_NONE) {
        return len == sizeof("255.255.255.255") - 1
               && ngx_memcmp(hostname, "255.255.255.255", len) == 0;
    }

    /* ngx_inet_addr checks the values but accepts empty and padded octets. */
    end = hostname + len;
    for (p = hostname; p < end; p = dot + 1) {
        dot = memchr(p, '.', end - p);
        n = (dot != NULL ? dot : end) - p;

        if (n == 0 || n > 3 || (n > 1 && *p == '0')) {
            return 0;
        }

        if (dot == NULL) {
            return 1;
        }
    }

    return 0;
}


static ngx_flag_t
ngx_http_lua_resolver_is_literal(const u_char *hostname, size_t len)
{
    in_addr_t         addr;

#if (NGX_HAVE_INET6)
    size_t            prefix_len;
    u_char           *dst, text[NGX_INET6_ADDRSTRLEN];
    const u_char     *p, *end, *suffix;
    struct in6_addr   in6;
#endif

    if (ngx_http_lua_resolver_parse_ipv4(hostname, len, &addr)) {
        return 1;
    }

#if (NGX_HAVE_INET6)
    if (len < 2 || len > sizeof(text) || memchr(hostname, ':', len) == NULL
        || (hostname[0] == ':' && hostname[1] != ':')
        || (hostname[len - 1] == ':' && hostname[len - 2] != ':'))
    {
        return 0;
    }

    if (memchr(hostname, '.', len) == NULL) {
        if (ngx_inet6_addr((u_char *) hostname, len, in6.s6_addr) == NGX_OK) {
            return 1;
        }

        if (hostname[len - 1] != ':') {
            return 0;
        }

        /* Expand a sole trailing :: when it stands for one zero group. */
        end = hostname + len - 2;
        for (p = hostname; p < end; p++) {
            if (p[0] == ':' && p[1] == ':') {
                return 0;
            }
        }

        ngx_memcpy(text, hostname, len - 1);
        text[len - 1] = '0';
        return ngx_inet6_addr(text, len, in6.s6_addr) == NGX_OK;
    }

    /* Validate the dotted suffix and feed it to ngx_inet6_addr in hex form.
     * This also avoids confusing 255.255.255.255 with INADDR_NONE. */
    end = hostname + len;
    for (suffix = end; suffix > hostname && suffix[-1] != ':'; suffix--) {
        /* void */
    }

    prefix_len = suffix - hostname;
    if (prefix_len == 0 || prefix_len > sizeof(text) - (sizeof("ffff:ffff") - 1)
        || !ngx_http_lua_resolver_parse_ipv4(suffix, end - suffix, &addr))
    {
        return 0;
    }

    addr = ntohl(addr);
    dst = ngx_cpymem(text, hostname, prefix_len);
    dst = ngx_sprintf(dst, "%uxi:%uxi", (ngx_uint_t) (addr >> 16),
                      (ngx_uint_t) (addr & 0xffff));

    return ngx_inet6_addr(text, dst - text, in6.s6_addr) == NGX_OK;
#else
    return 0;
#endif
}


static ngx_int_t
ngx_http_lua_resolver_result(ngx_resolver_ctx_t *rctx,
    ngx_http_lua_resolver_ctx_t *ctx, u_char *buf, size_t *len)
{
    ngx_uint_t            i;
    ngx_resolver_addr_t  *addr;

    if (rctx->state) {
        *len = ngx_snprintf(buf, *len, "%V could not be resolved (%i: %s)",
                            &rctx->name, rctx->state,
                            ngx_resolver_strerror(rctx->state))
               - buf;
        return NGX_ERROR;
    }

    for (i = 0; i < rctx->naddrs; i++) {
        addr = &rctx->addrs[i];
        if ((addr->sockaddr->sa_family == AF_INET && ctx->ipv4)
#if (NGX_HAVE_INET6)
            || (addr->sockaddr->sa_family == AF_INET6 && ctx->ipv6)
#endif
           )
        {
            *len = ngx_sock_ntop(addr->sockaddr, addr->socklen, buf, *len, 0);
            return NGX_OK;
        }
    }

    *len = ngx_snprintf(buf, *len, "no suitable address found for %V out of "
                        "%ui received", &rctx->name, rctx->naddrs)
           - buf;
    return NGX_ERROR;
}


static void
ngx_http_lua_resolver_handler(ngx_resolver_ctx_t *rctx)
{
    int                              nrets;
    size_t                           len;
    u_char                           buf[NGX_MAX_ERROR_STR];
    lua_State                       *L;
    ngx_int_t                        rc;
    ngx_http_request_t              *r;
    ngx_http_lua_co_ctx_t           *coctx;
    ngx_http_lua_resolver_ctx_t      *ctx;
    ngx_http_lua_resolver_result_t   *result;

    ctx = rctx->data;
    result = ctx->result;
    coctx = ctx->coctx;

    if (result != NULL) {
        result->rc = NGX_ERROR;

        if (coctx != NULL) {
            result->rc = ngx_http_lua_resolver_result(rctx, ctx, result->buf,
                                                      result->len);

        } else {
            *result->len = ngx_snprintf(result->buf, *result->len,
                                        "resolver lookup canceled")
                           - result->buf;
        }

        ngx_resolve_name_done(rctx);
        return;
    }

    if (coctx == NULL) {
        if (ctx->cancel_event.posted) {
            ngx_delete_posted_event(&ctx->cancel_event);
        }

        ngx_resolve_name_done(rctx);
        ngx_free(ctx);
        return;
    }

    r = ctx->request;
    len = sizeof(buf);
    rc = ngx_http_lua_resolver_result(rctx, ctx, buf, &len);

    ngx_resolve_name_done(rctx);
    ngx_free(ctx);
    ngx_http_lua_set_co_ctx_cleanup(coctx, NULL, r);

    L = ngx_http_lua_get_co_ctx_vm(coctx);
    nrets = 1;

    if (rc != NGX_OK) {
        lua_pushnil(L);
        nrets = 2;
    }

    lua_pushlstring(L, (const char *) buf, len);
    ngx_http_lua_co_ctx_resume_helper(coctx, nrets);
}


static void
ngx_http_lua_resolver_cleanup(void *data)
{
    ngx_http_lua_resolver_ctx_t  *ctx;
    ngx_http_lua_co_ctx_t        *coctx = data;

    ctx = ngx_http_lua_get_co_ctx_data(coctx);
    ctx->coctx = NULL;
    coctx->data = NULL;

    /* A resolver callback may still be walking the list of waiters. */
    if (ctx->result == NULL) {
        ngx_post_event(&ctx->cancel_event, &ngx_posted_events);
    }
}


static void
ngx_http_lua_resolver_cancel(ngx_event_t *ev)
{
    ngx_resolver_ctx_t           *rctx = ev->data;
    ngx_http_lua_resolver_ctx_t  *ctx = rctx->data;

    ngx_log_debug0(NGX_LOG_DEBUG_HTTP, ev->log, 0,
                   "lua resolver canceled lookup");

    ngx_resolve_name_done(rctx);
    ngx_free(ctx);
}

/* vi:set ft=c ts=4 sw=4 et fdm=marker: */
