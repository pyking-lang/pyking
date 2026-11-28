/* The C implementation of the names declared in fs_external.pyk. The
   program that imports it declares these from the signatures, so there
   is no header to write here: a name is <module>_<field>, and a String
   is a const char *.

   A Bool is the one type the two C targets spell differently: `c89`
   declares it `int` and `c23` declares it `bool`. One file serving both
   has to agree with whichever it is compiled under, which is what the
   block below is for.

   The last call's failure is kept as fs_external.pyk numbers it, from
   `errno`. The names ENOENT and the rest are POSIX's rather than ISO
   C's, so each is used only where <errno.h> has it. A file is read in
   pieces rather than measured with fseek first: a directory opens for
   reading on some systems, and only reading it says what it is. Text is
   checked to be UTF-8, as every other target checks it.

   host_read's String is allocated as the block below says. */

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 199901L
#include <stdbool.h>
#else
typedef int bool;
#define true 1
#define false 0
#endif

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* c23-gc compiles this file with PYKING_GC defined: a String then comes
   from bdwgc, the collector the program links, and is freed once nothing
   holds it. Plain C (c89, c99, c23) mallocs it and never frees it, as
   the C backend does for the Strings it makes (docs/target_c.md,
   "Memory"). */
#ifdef PYKING_GC
#include <gc.h>
#define PYK_ALLOC GC_MALLOC_ATOMIC
#define PYK_REALLOC GC_REALLOC
#else
#define PYK_ALLOC malloc
#define PYK_REALLOC realloc
#endif

const char *fs_host_read(const char *filename);
void fs_host_write(const char *filename, const char *text);
int fs_host_error(void);
const char *fs_host_error_text(void);
bool fs_exists(const char *filename);

static int fs_error = 0;
static const char *fs_error_text = "";

static void fs_failed(int kind, const char *text)
{
    fs_error = kind;
    fs_error_text = text;
}

/* The kind an errno stands for, with the system's own words. */
static void fs_from_errno(int code)
{
    int kind = 6;
#ifdef ENOENT
    if (code == ENOENT) kind = 1;
#endif
#ifdef EACCES
    if (code == EACCES) kind = 2;
#endif
#ifdef EPERM
    if (code == EPERM) kind = 2;
#endif
#ifdef EISDIR
    if (code == EISDIR) kind = 3;
#endif
#ifdef EEXIST
    if (code == EEXIST) kind = 7;
#endif
#ifdef ENOTDIR
    if (code == ENOTDIR) kind = 8;
#endif
#ifdef ENOTEMPTY
    if (code == ENOTEMPTY) kind = 9;
#endif
    fs_failed(kind, strerror(code));
}

/* Whether the first `length` bytes at `text` are UTF-8: each sequence of
   the length its first byte says, no surrogate, nothing past U+10FFFF,
   nothing written longer than it needs. */
static bool fs_valid_utf8(const unsigned char *text, size_t length)
{
    size_t i = 0;
    while (i < length) {
        unsigned char c = text[i];
        size_t extra;
        unsigned long point;
        size_t k;
        if (c < 0x80) {
            i += 1;
            continue;
        } else if (c >= 0xC2 && c <= 0xDF) {
            extra = 1;
            point = c & 0x1F;
        } else if (c >= 0xE0 && c <= 0xEF) {
            extra = 2;
            point = c & 0x0F;
        } else if (c >= 0xF0 && c <= 0xF4) {
            extra = 3;
            point = c & 0x07;
        } else {
            return false;
        }
        for (k = 1; k <= extra; k++) {
            if (i + k >= length || (text[i + k] & 0xC0) != 0x80) {
                return false;
            }
            point = (point << 6) | (text[i + k] & 0x3F);
        }
        if ((extra == 2 && point < 0x800) || (extra == 3 && point < 0x10000)
            || (point >= 0xD800 && point <= 0xDFFF) || point > 0x10FFFF) {
            return false;
        }
        i += extra + 1;
    }
    return true;
}

const char *fs_host_read(const char *filename)
{
    FILE *handle;
    char *buffer;
    size_t size = 4096;
    size_t length = 0;
    size_t got;

    fs_failed(0, "");
    errno = 0;
    handle = fopen(filename, "rb");
    if (handle == NULL) {
        fs_from_errno(errno);
        return "";
    }
    buffer = PYK_ALLOC(size + 1);
    for (;;) {
        got = fread(buffer + length, 1, size - length, handle);
        length += got;
        if (length < size) {
            break;
        }
        size *= 2;
        buffer = PYK_REALLOC(buffer, size + 1);
    }
    if (ferror(handle)) {
        int code = errno;
        fclose(handle);
        fs_from_errno(code);
        return "";
    }
    fclose(handle);
    buffer[length] = '\0';
    if (!fs_valid_utf8((const unsigned char *)buffer, length)) {
        fs_failed(4, "not UTF-8");
        return "";
    }
    return buffer;
}

void fs_host_write(const char *filename, const char *text)
{
    FILE *handle;
    fs_failed(0, "");
    errno = 0;
    handle = fopen(filename, "wb");
    if (handle == NULL) {
        fs_from_errno(errno);
        return;
    }
    if (fputs(text, handle) == EOF) {
        fs_from_errno(errno);
    }
    if (fclose(handle) != 0 && fs_error == 0) {
        fs_from_errno(errno);
    }
}

int fs_host_error(void)
{
    return fs_error;
}

const char *fs_host_error_text(void)
{
    return fs_error_text;
}

/* A file is there, and is not a directory: reading one byte of a
   directory fails where opening it may not. */
bool fs_exists(const char *filename)
{
    FILE *handle = fopen(filename, "rb");
    bool file;
    if (handle == NULL) {
        return false;
    }
    (void)fgetc(handle);
    file = !ferror(handle);
    fclose(handle);
    return file;
}
