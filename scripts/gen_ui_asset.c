/* gen_ui_asset.c -- convert web/index.html into build/pulse_ui_asset.h.
 *
 * Build-time helper only; never runs on the QNX target. Standard C99 with
 * only <stdio.h> and <stdlib.h>, so it compiles with any host C compiler
 * (gcc, cc, clang, qcc-as-host) on Linux, macOS, WSL or Windows (MinGW).
 * No Unix CLI tools (od, wc, awk, cmp, dd) are required.
 */
#include <stdio.h>
#include <stdlib.h>

/* ---------- tiny dynamic string buffer ---------- */
typedef struct {
    char  *data;
    size_t len;
    size_t cap;
} Str;

static int str_grow(Str *s, size_t need) {
    if (s->len + need + 1 <= s->cap) return 1;
    size_t ncap = s->cap ? s->cap * 2 : 4096;
    while (ncap < s->len + need + 1) ncap *= 2;
    char *nb = (char *) realloc(s->data, ncap);
    if (!nb) return 0;
    s->data = nb;
    s->cap = ncap;
    return 1;
}

static int str_append(Str *s, const char *p) {
    size_t n = 0;
    while (p[n]) n++;
    if (!str_grow(s, n)) return 0;
    for (size_t i = 0; i < n; i++) s->data[s->len++] = p[i];
    s->data[s->len] = '\0';
    return 1;
}

static int str_append_char(Str *s, char c) {
    if (!str_grow(s, 1)) return 0;
    s->data[s->len++] = c;
    s->data[s->len] = '\0';
    return 1;
}

/* ---------- argument parsing ---------- */
static const char *arg_value(int argc, char **argv, const char *name) {
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] == '-' && argv[i][1] == '-' ) {
            /* compare option name */
            const char *opt = argv[i] + 2;
            size_t j = 0;
            while (name[j] && opt[j] == name[j]) j++;
            if (name[j] == '\0' && opt[j] == '\0' && i + 1 < argc) {
                return argv[i + 1];
            }
            /* --name=value form */
            if (name[j] == '\0' && opt[j] == '=') {
                return opt + j + 1;
            }
        }
    }
    return NULL;
}

/* ---------- helpers ---------- */
static size_t cstrlen(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    return n;
}

static int contains_ci(const unsigned char *hay, size_t hlen, const char *needle) {
    size_t nlen = cstrlen(needle);
    if (nlen == 0 || hlen < nlen) return 0;
    for (size_t i = 0; i + nlen <= hlen; i++) {
        size_t j;
        for (j = 0; j < nlen; j++) {
            unsigned char a = hay[i + j];
            unsigned char b = (unsigned char) needle[j];
            if (a >= 'A' && a <= 'Z') a = (unsigned char)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (unsigned char)(b - 'A' + 'a');
            if (a != b) break;
        }
        if (j == nlen) return 1;
    }
    return 0;
}

static unsigned char *read_file(const char *path, size_t *outlen, int *err) {
    FILE *f = fopen(path, "rb");
    if (!f) { *err = 1; return NULL; }
    size_t cap = 65536, len = 0;
    unsigned char *buf = (unsigned char *) malloc(cap);
    if (!buf) { fclose(f); *err = 2; return NULL; }
    size_t n;
    while ((n = fread(buf + len, 1, cap - len, f)) > 0) {
        len += n;
        if (len == cap) {
            size_t ncap = cap * 2;
            unsigned char *nb = (unsigned char *) realloc(buf, ncap);
            if (!nb) { free(buf); fclose(f); *err = 2; return NULL; }
            buf = nb;
            cap = ncap;
        }
    }
    if (ferror(f)) { free(buf); fclose(f); *err = 3; return NULL; }
    fclose(f);
    *outlen = len;
    *err = 0;
    return buf;
}

static char *read_text_file(const char *path, size_t *outlen) {
    size_t len = 0;
    int err = 0;
    unsigned char *buf = read_file(path, &len, &err);
    if (!buf) return NULL;
    char *s = (char *) malloc(len + 1);
    if (!s) { free(buf); return NULL; }
    for (size_t i = 0; i < len; i++) s[i] = (char) buf[i];
    s[len] = '\0';
    free(buf);
    *outlen = len;
    return s;
}

static int write_if_changed(const char *path, const char *text, size_t len) {
    /* returns 1 if written, 0 if unchanged */
    size_t oldlen = 0;
    char *old = read_text_file(path, &oldlen);
    if (old && oldlen == len) {
        size_t i;
        for (i = 0; i < len; i++) if (old[i] != text[i]) break;
        if (i == len) { free(old); return 0; }
    }
    free(old);
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    if (len && fwrite(text, 1, len, f) != len) { fclose(f); return -1; }
    fclose(f);
    return 1;
}

static int replace_backslashes(char *s) {
    for (size_t i = 0; s[i]; i++) if (s[i] == '\\') s[i] = '/';
    return 0;
}

int main(int argc, char **argv) {
    const char *input  = arg_value(argc, argv, "input");
    const char *output = arg_value(argc, argv, "output");
    if (!input || !output) {
        fprintf(stderr, "usage: %s --input <html> --output <header>\n", argv[0]);
        return 1;
    }

    size_t datalen = 0;
    int err = 0;
    unsigned char *data = read_file(input, &datalen, &err);
    if (err == 1) { fprintf(stderr, "error: cannot read %s\n", input); return 1; }
    if (err >= 2) { fprintf(stderr, "error: out of memory reading %s\n", input); return 1; }
    if (datalen == 0) { fprintf(stderr, "error: %s is empty\n", input); free(data); return 1; }
    if (!contains_ci(data, datalen, "<html") || !contains_ci(data, datalen, "</html>")) {
        fprintf(stderr, "error: %s is not a complete HTML document\n", input);
        free(data);
        return 1;
    }

    /* build header text */
    Str s;
    s.data = NULL; s.len = 0; s.cap = 0;

#define APPEND(lit) do { if (!str_append(&s, (lit))) { fprintf(stderr, "error: out of memory\n"); free(data); free(s.data); return 1; } } while (0)
#define APPENDC(c)  do { if (!str_append_char(&s, (c))) { fprintf(stderr, "error: out of memory\n"); free(data); free(s.data); return 1; } } while (0)

    /* prologue */
    {
        char src[4096];
        size_t n = cstrlen(input);
        if (n >= sizeof src) n = sizeof src - 1;
        for (size_t i = 0; i < n; i++) src[i] = input[i];
        src[n] = '\0';
        replace_backslashes(src);

        /* assemble prologue line by line */
        APPEND("/* Generated by scripts/gen_ui_asset.c from ");
        APPEND(src);
        APPEND(" -- do not edit.\n * Build output: git-ignored and regenerated by `make`. */\n");
        APPEND("#ifndef PULSE_UI_ASSET_H\n#define PULSE_UI_ASSET_H\n\n#include <stddef.h>\n\n");
        APPEND("/* Served verbatim as GET / by src/pulsed.c. PULSE_UI_HTML_LEN is the document\n");
        APPEND(" * length in bytes; the extra trailing NUL is not counted, so the array can\n");
        APPEND(" * also be used as a NUL-terminated C string. */\n");
        APPEND("static const unsigned char PULSE_UI_HTML[] = {\n");
    }

    /* 16 bytes per line */
    for (size_t off = 0; off < datalen; off += 16) {
        APPEND("    ");
        size_t end = off + 16;
        if (end > datalen) end = datalen;
        for (size_t i = off; i < end; i++) {
            char buf[8];
            /* format 0xNN, */
            unsigned int b = data[i];
            buf[0] = '0'; buf[1] = 'x';
            const char *hex = "0123456789abcdef";
            buf[2] = hex[(b >> 4) & 0xf];
            buf[3] = hex[b & 0xf];
            buf[4] = ',';
            buf[5] = ' ';
            buf[6] = '\0';
            /* trim trailing space on last byte of line */
            if (i + 1 == end) {
                buf[5] = '\0';
                APPEND(buf);
            } else {
                APPEND(buf);
            }
        }
        APPENDC('\n');
    }

    APPEND("    0x00\n};\n\nstatic const size_t PULSE_UI_HTML_LEN = ");
    /* format length + u; */
    {
        char num[32];
        size_t ni = 0;
        /* simple decimal formatting */
        unsigned long v = (unsigned long) datalen;
        char tmp[32];
        size_t ti = 0;
        if (v == 0) tmp[ti++] = '0';
        while (v > 0) { tmp[ti++] = (char)('0' + (v % 10)); v /= 10; }
        /* reverse */
        while (ti > 0) num[ni++] = tmp[--ti];
        num[ni] = '\0';
        APPEND(num);
    }
    APPEND("u;\n\n#endif /* PULSE_UI_ASSET_H */\n");

#undef APPEND
#undef APPENDC

    /* self-check: count 0x occurrences == datalen + 1 */
    {
        size_t emitted = 0;
        for (size_t i = 0; i + 1 < s.len; i++) {
            if (s.data[i] == '0' && s.data[i+1] == 'x') emitted++;
        }
        if (emitted != datalen + 1) {
            fprintf(stderr, "error: generated %lu byte(s), expected %lu\n",
                    (unsigned long) (emitted > 0 ? emitted - 1 : 0),
                    (unsigned long) datalen);
            free(data); free(s.data);
            return 1;
        }
    }

    int wr = write_if_changed(output, s.data, s.len);
    if (wr < 0) {
        fprintf(stderr, "error: cannot write %s\n", output);
        free(data); free(s.data);
        return 1;
    }
    fprintf(stdout, "%s %s (%lu bytes of HTML, %lu bytes of header)\n",
            wr ? "generated" : "unchanged", output,
            (unsigned long) datalen, (unsigned long) s.len);

    free(data);
    free(s.data);
    return 0;
}
