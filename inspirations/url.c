#include <arpa/inet.h>
#include <curl/curl.h>
#include <idn2.h>
#include <lua.h>
#include <lauxlib.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unictype.h>
#include <unistr.h>
#include <uriparser/Uri.h>

static int allowed_iri(uint32_t c, int query) {
    if (uc_is_property_white_space(c)) return 0;
    if ((c >= 0xa0 && c <= 0xd7ff) || (c >= 0xf900 && c <= 0xfdcf) ||
        (c >= 0xfdf0 && c <= 0xffef) ||
        (c >= 0x10000 && c <= 0xdfffd && (c & 0xffff) <= 0xfffd) ||
        (c >= 0xe1000 && c <= 0xefffd)) return 1;
    return query && ((c >= 0xe000 && c <= 0xf8ff) ||
                     (c >= 0xf0000 && c <= 0xffffd) ||
                     (c >= 0x100000 && c <= 0x10fffd));
}

static int trim(lua_State *L) {
    size_t n, start = 0, end = 0, pos = 0;
    const uint8_t *s = (const uint8_t *)luaL_checklstring(L, 1, &n);
    int seen = 0;
    while (pos < n) {
        ucs4_t c;
        int len = u8_mbtouc(&c, s + pos, n - pos);
        if (len <= 0 || (c == 0xfffd && !(len == 3 && s[pos] == 0xef &&
                                            s[pos + 1] == 0xbf && s[pos + 2] == 0xbd))) {
            lua_pushlstring(L, (const char *)s, n);
            return 1;
        }
        if (!uc_is_property_white_space(c)) {
            if (!seen) start = pos;
            end = pos + (size_t)len;
            seen = 1;
        }
        pos += (size_t)len;
    }
    lua_pushlstring(L, (const char *)s + start, end - start);
    return 1;
}

static int hex(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int invalid_port(const char *s, size_t n) {
    const char *p, *end = s + n, *authority, *port = NULL;
    unsigned long value = 0;
    if (n >= 7 && strncasecmp(s, "http://", 7) == 0) authority = s + 7;
    else if (n >= 8 && strncasecmp(s, "https://", 8) == 0) authority = s + 8;
    else return 0;
    for (p = authority; p < end && *p != '/' && *p != '?' && *p != '#'; p++) {
        if (*p == '@') return 0;
    }
    end = p;
    if (authority == end) return 0;
    if (*authority == '[') {
        p = memchr(authority, ']', (size_t)(end - authority));
        if (!p || ++p == end || *p != ':') return 0;
        port = p + 1;
    } else {
        p = memchr(authority, ':', (size_t)(end - authority));
        if (!p || p == authority) return 0;
        port = p + 1;
    }
    if (port == end) return 1;
    for (p = port; p < end; p++) {
        if (*p < '0' || *p > '9') return 1;
        value = value * 10 + (unsigned)(*p - '0');
        if (value > 65535) return 1;
    }
    return 0;
}

static int domain_valid(const UriUriA *uri, int *local_host) {
    const char *p = uri->hostText.first, *end = uri->hostText.afterLast;
    unsigned char *decoded = NULL, *ascii = NULL;
    CURLU *curl = NULL;
    char *parsed = NULL, *url = NULL;
    size_t n, i, label = 0, labels = 1;
    int ok = 0;
    if (!p || p == end || uri->hostData.ip4 || uri->hostData.ip6 ||
        uri->hostData.ipFuture.first) return 0;
    n = (size_t)(end - p);
    decoded = malloc(n + 1);
    if (!decoded) goto done;
    for (i = 0; p < end; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '%') {
            if (end - p < 3 || hex(p[1]) < 0 || hex(p[2]) < 0) goto done;
            c = (unsigned char)(hex(p[1]) * 16 + hex(p[2]));
            p += 2;
        }
        if (!c) goto done;
        decoded[i++] = c;
    }
    decoded[i] = 0;
    if (u8_check(decoded, i)) goto done;
    if (idn2_lookup_u8(decoded, &ascii,
                       IDN2_NONTRANSITIONAL | IDN2_ALABEL_ROUNDTRIP) != IDN2_OK)
        goto done;
    n = strlen((char *)ascii);
    if (n && ascii[n - 1] == '.') ascii[--n] = 0;
    if (!n || n > 253) goto done;
    for (i = 0; i <= n; i++) {
        unsigned char c = ascii[i];
        if (c == '.' || c == 0) {
            if (!label || label > 63 || ascii[i - label] == '-' ||
                ascii[i - 1] == '-') goto done;
            if (c == '.') labels++;
            label = 0;
        } else {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-')) goto done;
            if (c >= 'A' && c <= 'Z') ascii[i] = c + ('a' - 'A');
            label++;
        }
    }
    for (i = 0; i < n; i++) {
        if ((i == 0 || ascii[i - 1] == '.') &&
            (!strcmp((char *)ascii + i, "localhost") ||
             !strcmp((char *)ascii + i, "local") ||
             !strcmp((char *)ascii + i, "home.arpa"))) {
            *local_host = 1;
            goto done;
        }
    }
    if (labels < 2) goto done;
    url = malloc(n + 9);
    if (!url) goto done;
    memcpy(url, "http://", 7);
    memcpy(url + 7, ascii, n);
    memcpy(url + 7 + n, "/", 2);
    curl = curl_url();
    if (!curl || curl_url_set(curl, CURLUPART_URL, url, 0) != CURLUE_OK ||
        curl_url_get(curl, CURLUPART_HOST, &parsed, 0) != CURLUE_OK) goto done;
    {
        struct in_addr address;
        if (inet_pton(AF_INET, parsed, &address) == 1) goto done;
    }
    ok = 1;
done:
    curl_free(parsed);
    curl_url_cleanup(curl);
    free(url);
    idn2_free(ascii);
    free(decoded);
    return ok;
}

static int valid(lua_State *L) {
    size_t n, pos, out = 0;
    const uint8_t *s = (const uint8_t *)luaL_checklstring(L, 1, &n);
    char *encoded;
    UriUriA uri = {0};
    int ok = 0, query = 0, fragment = 0, bad_escape = 0, whitespace = 0;
    int local_host = 0;
    static const char digits[] = "0123456789ABCDEF";
    if (n > (SIZE_MAX - 1) / 3 || u8_check(s, n)) goto done;
    encoded = malloc(n * 3 + 1);
    if (!encoded) goto done;
    for (pos = 0; pos < n;) {
        ucs4_t c;
        int len = u8_mbtouc(&c, s + pos, n - pos);
        if (len <= 0) goto cleanup;
        if (uc_is_property_white_space(c)) {
            whitespace = 1;
            goto cleanup;
        }
        if (c < 128) {
            if (c <= 0x20 || c == 0x7f) goto cleanup;
            if (c == '%' && (n - pos < 3 || hex(s[pos + 1]) < 0 ||
                             hex(s[pos + 2]) < 0)) bad_escape = 1;
            if (c == '?' && !fragment) query = 1;
            if (c == '#') { query = 0; fragment = 1; }
            encoded[out++] = (char)c;
        } else {
            if (!allowed_iri(c, query)) goto cleanup;
            for (int j = 0; j < len; j++) {
                unsigned char b = s[pos + (size_t)j];
                encoded[out++] = '%';
                encoded[out++] = digits[b >> 4];
                encoded[out++] = digits[b & 15];
            }
        }
        pos += (size_t)len;
    }
    encoded[out] = 0;
    if (uriParseSingleUriA(&uri, encoded, NULL) != URI_SUCCESS) goto cleanup;
    if (!uri.scheme.first ||
        !(((uri.scheme.afterLast - uri.scheme.first == 4) &&
           strncasecmp(uri.scheme.first, "http", 4) == 0) ||
          ((uri.scheme.afterLast - uri.scheme.first == 5) &&
           strncasecmp(uri.scheme.first, "https", 5) == 0)) ||
        uri.userInfo.first || !domain_valid(&uri, &local_host)) goto cleanup;
    if (uri.portText.first) {
        unsigned long port = 0;
        const char *p = uri.portText.first;
        if (p == uri.portText.afterLast) goto cleanup;
        while (p < uri.portText.afterLast) {
            if (*p < '0' || *p > '9') goto cleanup;
            port = port * 10 + (unsigned)(*p++ - '0');
            if (port > 65535) goto cleanup;
        }
    }
    ok = 1;
cleanup:
    uriFreeUriMembersA(&uri);
    free(encoded);
done:
    lua_pushboolean(L, ok);
    if (!ok && whitespace)
        lua_pushliteral(L, "Remove whitespace within the URL, or encode spaces in the path or query as %20.");
    else if (!ok && bad_escape)
        lua_pushliteral(L, "Percent escapes must contain two hexadecimal digits.");
    else if (!ok && invalid_port((const char *)s, n))
        lua_pushliteral(L, "Enter a port number between 0 and 65535.");
    else if (!ok && local_host)
        lua_pushliteral(L, "Use a host outside localhost, local, and home.arpa and their subdomains.");
    else
        lua_pushnil(L);
    return 2;
}

int luaopen_inspirations_url(lua_State *L) {
    static const luaL_Reg functions[] = {{"valid", valid}, {"trim", trim},
                                        {NULL, NULL}};
    luaL_newlib(L, functions);
    return 1;
}
