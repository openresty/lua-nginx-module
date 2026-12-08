/* Test client for a body sent in two TLS 1.3 early-data records. */
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static SSL *
open_connection(SSL_CTX *ctx, const char *address)
{
    SSL *ssl;
    BIO *bio;

    ssl = SSL_new(ctx);
    bio = BIO_new_connect(address);
    if (ssl == NULL || bio == NULL || BIO_do_connect(bio) <= 0) {
        return NULL;
    }

    SSL_set_bio(ssl, bio, bio);
    SSL_set_connect_state(ssl);
    return ssl;
}

static int
read_response(SSL *ssl, const char *body)
{
    char response[2048];
    int n;
    char *payload;
    size_t used = 0;

    while (used < sizeof(response) - 1) {
        n = SSL_read(ssl, response + used, sizeof(response) - 1 - used);
        if (n <= 0) {
            break;
        }
        used += n;
        response[used] = '\0';
        payload = strstr(response, "\r\n\r\n");
        if (payload != NULL && strcmp(payload + 4, body) == 0) {
            return strncmp(response, "HTTP/1.1 200 ", 13) == 0;
        }
    }
    return 0;
}

static int
get(SSL *ssl, const char *path, const char *body)
{
    char request[128];
    int len = snprintf(request, sizeof(request),
                       "GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n", path);

    return SSL_write(ssl, request, len) == len && read_response(ssl, body);
}

static int
run(const char *address, size_t pipeline_len)
{
    static const char next[] = "GET /next HTTP/1.1\r\nHost: localhost\r\nX-Pad: ";
    char post[128], payload[8 + 513];
    SSL_CTX *ctx;
    SSL *ssl, *control;
    SSL_SESSION *session;
    size_t n;

    ctx = SSL_CTX_new(TLS_client_method());
    if (ctx == NULL || !SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION)) {
        return 0;
    }
    ssl = open_connection(ctx, address);
    if (ssl == NULL || !get(ssl, "/reset", "warm")) {
        return 0;
    }

    session = SSL_get1_session(ssl);
    control = ssl;

    snprintf(post, sizeof(post), "POST /early?size=%zu HTTP/1.1\r\n"
             "Host: localhost\r\nContent-Length: 8\r\n\r\n", pipeline_len);
    ssl = open_connection(ctx, address);
    if (ssl == NULL || session == NULL || !SSL_SESSION_get_max_early_data(session)
        || !SSL_set_session(ssl, session)
        || !SSL_write_early_data(ssl, post, strlen(post), &n)
        || n != strlen(post))
    {
        return 0;
    }

    /* Wait on the warm connection before sending the next early-data record
     * and again before finishing the handshake on the resumed connection. */
    memcpy(payload, "12345678", 8);
    memcpy(payload + 8, next, sizeof(next) - 1);
    memset(payload + 8 + sizeof(next) - 1, 'x',
           pipeline_len - (sizeof(next) - 1) - 4);
    memcpy(payload + 8 + pipeline_len - 4, "\r\n\r\n", 4);

    if (!get(control, "/canceled", "ok")
        || !SSL_write_early_data(ssl, payload, 8 + pipeline_len, &n)
        || n != 8 + pipeline_len
        || !get(control, "/drained", "ok") || SSL_connect(ssl) != 1
        || SSL_get_early_data_status(ssl) != SSL_EARLY_DATA_ACCEPTED
        || !read_response(ssl, "done")
        || !get(control, "/release", "ok") || !read_response(ssl, "next")
        || !get(ssl, "/warm", "warm"))
    {
        return 0;
    }

    SSL_shutdown(ssl);
    SSL_free(ssl);
    SSL_shutdown(control);
    SSL_free(control);
    SSL_SESSION_free(session);
    SSL_CTX_free(ctx);
    return 1;
}

int
main(int argc, char **argv)
{
    alarm(8);
    if (argc != 2 || !run(argv[1], 512) || !run(argv[1], 513)) {
        ERR_print_errors_fp(stderr);
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
}
