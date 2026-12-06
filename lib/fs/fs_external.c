/* The C implementation of the names declared in fs_external.pyk. The
   program that imports it declares these from the signatures, so there
   is no header to write here: a name is <module>_<field>, and a String
   is a const char *.

   A Bool is the one type the two C targets spell differently: `c89`
   declares it `int` and `c23` declares it `bool`. One file serving both
   has to agree with whichever it is compiled under, which is what the
   block below is for.

   The last call's failure is kept as fs_external.pyk numbers it, from
   `errno`, and on Windows from GetLastError where a Win32 call failed.
   The names ENOENT and the rest are POSIX's rather than ISO C's, so
   each is used only where <errno.h> has it. A file is read in pieces
   rather than measured with fseek first: a directory opens for reading
   on some systems, and only reading it says what it is. Text is checked
   to be UTF-8, as every other target checks it.

   Directories, links and the rest are not ISO C: POSIX has them, and
   Windows its own calls (`_WIN32`). On Windows every path crosses as
   UTF-16, converted from and to Pyking's UTF-8 at each call, so a name
   outside ASCII is the same file there as everywhere else.

   Strings this file answers are allocated as the block further down
   says. */

/* What a strict -std=c89 hides unless asked for: POSIX and its X/Open
   part (realpath, mkdtemp, symlink, lstat), and on macOS the rest of
   what its headers declare. */
#ifndef _WIN32
#define _XOPEN_SOURCE 700
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#else
/* GetFinalPathNameByHandleW is Vista's. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#endif

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 199901L
#include <stdbool.h>
#else
typedef int bool;
#define true 1
#define false 0
#endif

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <wchar.h>
#else
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#endif

/* c23-gc compiles this file with PYKING_GC defined: a String then comes
   from bdwgc, the collector the program links, and is freed once nothing
   holds it. Plain C (c89, c99, c23) mallocs it and never frees it, as
   the C backend does for the Strings it makes (docs/target_c.md,
   "Memory"). What is only this file's own -- a reader's buffer -- is
   malloc'd and freed here on both. */
#ifdef PYKING_GC
#include <gc.h>
#define PYK_ALLOC GC_MALLOC_ATOMIC
#define PYK_ALLOC_POINTERS GC_MALLOC
#define PYK_REALLOC GC_REALLOC
#else
#define PYK_ALLOC malloc
#define PYK_ALLOC_POINTERS malloc
#define PYK_REALLOC realloc
#endif

const char *fs_host_read(const char *name);
void fs_host_write(const char *name, const char *text);
void fs_host_append(const char *name, const char *text);
void fs_host_create_new(const char *name, const char *text);
int fs_host_error(void);
const char *fs_host_error_text(void);
bool fs_exists(const char *name);
int fs_host_stat(const char *name, bool follow);
int fs_host_size(void);
int fs_host_modified(void);
bool fs_host_readonly(void);
int fs_host_list(const char *name);
const char *fs_host_entry(int i);
void fs_host_create_dir(const char *name);
void fs_host_remove_file(const char *name);
void fs_host_remove_dir(const char *name);
void fs_host_rename(const char *source, const char *dest);
int fs_host_copy_file(const char *source, const char *dest);
const char *fs_host_temp_dir(void);
const char *fs_host_make_temp(const char *prefix, bool dir);
const char *fs_host_canonical(const char *name);
void fs_host_set_readonly(const char *name, bool flag);
const char *fs_host_read_link(const char *name);
void fs_host_symlink(const char *target, const char *link);
int fs_host_open(const char *name, int mode);
const char *fs_host_read_line(int number);
const char *fs_host_read_chars(int number, int count);
bool fs_host_at_end(int number);
void fs_host_write_to(int number, const char *text);
void fs_host_flush(int number);
void fs_host_close(int number);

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
#ifdef EXDEV
    if (code == EXDEV) kind = 12;
#endif
    fs_failed(kind, strerror(code));
}

/* A copy of the first `n` bytes at `s`, as a String of its own. */
static char *fs_copy(const char *s, size_t n)
{
    char *out = (char *)PYK_ALLOC(n + 1);
    memcpy(out, s, n);
    out[n] = '\0';
    return out;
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

#ifdef _WIN32
/* The kind a Win32 error code stands for. Its words are left general:
   FormatMessage's are in the system's language and code page. */
static void fs_from_win32(DWORD code)
{
    switch (code) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_NAME:
        fs_failed(1, "No such file or directory");
        break;
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
    case ERROR_PRIVILEGE_NOT_HELD:
        fs_failed(2, "Permission denied");
        break;
    case ERROR_ALREADY_EXISTS:
    case ERROR_FILE_EXISTS:
        fs_failed(7, "File exists");
        break;
    case ERROR_DIRECTORY:
        fs_failed(8, "Not a directory");
        break;
    case ERROR_DIR_NOT_EMPTY:
        fs_failed(9, "Directory not empty");
        break;
    case ERROR_NOT_SAME_DEVICE:
        fs_failed(12, "Invalid cross-device link");
        break;
    default:
        fs_failed(6, "the system refused it");
        break;
    }
}

/* `text`, UTF-8, as the UTF-16 Windows names files in. */
static wchar_t *fs_wide(const char *text)
{
    int n = MultiByteToWideChar(CP_UTF8, 0, text, -1, NULL, 0);
    wchar_t *out = (wchar_t *)PYK_ALLOC(sizeof(wchar_t) * (size_t)(n > 0 ? n : 1));
    if (n <= 0 || MultiByteToWideChar(CP_UTF8, 0, text, -1, out, n) <= 0) {
        out[0] = 0;
    }
    return out;
}

/* UTF-16 from Windows, as a UTF-8 String. */
static const char *fs_narrow(const wchar_t *text)
{
    int n = WideCharToMultiByte(CP_UTF8, 0, text, -1, NULL, 0, NULL, NULL);
    char *out = (char *)PYK_ALLOC((size_t)(n > 0 ? n : 1));
    if (n <= 0 || WideCharToMultiByte(CP_UTF8, 0, text, -1, out, n, NULL, NULL) <= 0) {
        out[0] = '\0';
    }
    return out;
}
#endif

/* fopen, with the name converted where the system wants UTF-16. */
static FILE *fs_fopen(const char *name, const char *mode)
{
#ifdef _WIN32
    return _wfopen(fs_wide(name), fs_wide(mode));
#else
    return fopen(name, mode);
#endif
}

/* --- whole files --- */

const char *fs_host_read(const char *name)
{
    FILE *handle;
    char *buffer;
    size_t size = 4096;
    size_t length = 0;
    size_t got;

    fs_failed(0, "");
    errno = 0;
    handle = fs_fopen(name, "rb");
    if (handle == NULL) {
        fs_from_errno(errno);
        return "";
    }
    buffer = (char *)PYK_ALLOC(size + 1);
    for (;;) {
        got = fread(buffer + length, 1, size - length, handle);
        length += got;
        if (length < size) {
            break;
        }
        size *= 2;
        buffer = (char *)PYK_REALLOC(buffer, size + 1);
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

/* `text` written to an open handle, which is then closed. */
static void fs_put(FILE *handle, const char *text)
{
    if (fputs(text, handle) == EOF) {
        fs_from_errno(errno);
    }
    if (fclose(handle) != 0 && fs_error == 0) {
        fs_from_errno(errno);
    }
}

static void fs_put_named(const char *name, const char *text, const char *mode)
{
    FILE *handle;
    fs_failed(0, "");
    errno = 0;
    handle = fs_fopen(name, mode);
    if (handle == NULL) {
        fs_from_errno(errno);
        return;
    }
    fs_put(handle, text);
}

void fs_host_write(const char *name, const char *text)
{
    fs_put_named(name, text, "wb");
}

void fs_host_append(const char *name, const char *text)
{
    fs_put_named(name, text, "ab");
}

/* O_EXCL makes the file only where nothing is there, in one step. */
void fs_host_create_new(const char *name, const char *text)
{
    int fd;
    FILE *handle;
    fs_failed(0, "");
#ifdef _WIN32
    fd = _wopen(fs_wide(name), _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE);
#else
    fd = open(name, O_WRONLY | O_CREAT | O_EXCL, 0666);
#endif
    if (fd < 0) {
        fs_from_errno(errno);
        return;
    }
#ifdef _WIN32
    handle = _fdopen(fd, "wb");
#else
    handle = fdopen(fd, "wb");
#endif
    if (handle == NULL) {
        fs_from_errno(errno);
        return;
    }
    fs_put(handle, text);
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
bool fs_exists(const char *name)
{
    FILE *handle = fs_fopen(name, "rb");
    bool file;
    if (handle == NULL) {
        return false;
    }
    (void)fgetc(handle);
    file = !ferror(handle);
    fclose(handle);
    return file;
}

/* --- what is at a path --- */

static int fs_stat_size = 0;
static int fs_stat_modified = 0;
static bool fs_stat_readonly = false;

#ifdef _WIN32
int fs_host_stat(const char *name, bool follow)
{
    wchar_t *wide = fs_wide(name);
    struct __stat64 found;
    int kind;
    fs_failed(0, "");
    if (!follow) {
        DWORD attributes = GetFileAttributesW(wide);
        if (attributes == INVALID_FILE_ATTRIBUTES) {
            fs_from_win32(GetLastError());
            return -1;
        }
        if (attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
            fs_stat_size = 0;
            fs_stat_modified = 0;
            fs_stat_readonly = (attributes & FILE_ATTRIBUTE_READONLY) != 0;
            return 3;
        }
    }
    if (_wstat64(wide, &found) != 0) {
        fs_from_errno(errno);
        return -1;
    }
    kind = (found.st_mode & _S_IFDIR) ? 2 : (found.st_mode & _S_IFREG) ? 1 : 4;
    fs_stat_size = kind == 2 ? 0 : (found.st_size > INT_MAX ? INT_MAX : (int)found.st_size);
    fs_stat_modified = (int)found.st_mtime;
    fs_stat_readonly = (found.st_mode & _S_IWRITE) == 0;
    return kind;
}
#else
int fs_host_stat(const char *name, bool follow)
{
    struct stat found;
    int kind;
    fs_failed(0, "");
    if ((follow ? stat(name, &found) : lstat(name, &found)) != 0) {
        fs_from_errno(errno);
        return -1;
    }
    kind = S_ISLNK(found.st_mode) ? 3 : S_ISDIR(found.st_mode) ? 2 : S_ISREG(found.st_mode) ? 1 : 4;
    fs_stat_size = kind == 2 ? 0 : (found.st_size > INT_MAX ? INT_MAX : (int)found.st_size);
    fs_stat_modified = (int)found.st_mtime;
    fs_stat_readonly = (found.st_mode & 0222) == 0;
    return kind;
}
#endif

int fs_host_size(void)
{
    return fs_stat_size;
}

int fs_host_modified(void)
{
    return fs_stat_modified;
}

bool fs_host_readonly(void)
{
    return fs_stat_readonly;
}

/* --- directories --- */

static const char **fs_entries = NULL;
static int fs_entry_count = 0;
static int fs_entry_room = 0;

static void fs_add_entry(const char *entry)
{
    if (strcmp(entry, ".") == 0 || strcmp(entry, "..") == 0) {
        return;
    }
    if (fs_entry_count == fs_entry_room) {
        int room = fs_entry_room == 0 ? 16 : fs_entry_room * 2;
        const char **grown = (const char **)PYK_ALLOC_POINTERS(sizeof(const char *) * (size_t)room);
        if (fs_entry_count > 0) {
            memcpy(grown, fs_entries, sizeof(const char *) * (size_t)fs_entry_count);
        }
#ifndef PYKING_GC
        free((void *)fs_entries);
#endif
        fs_entries = grown;
        fs_entry_room = room;
    }
    fs_entries[fs_entry_count++] = fs_copy(entry, strlen(entry));
}

int fs_host_list(const char *name)
{
#ifdef _WIN32
    WIN32_FIND_DATAW found;
    HANDLE search;
    size_t length = strlen(name);
    char *pattern = (char *)PYK_ALLOC(length + 3);
    fs_failed(0, "");
    fs_entry_count = 0;
    memcpy(pattern, name, length);
    strcpy(pattern + length, (length > 0 && (name[length - 1] == '/' || name[length - 1] == '\\')) ? "*" : "\\*");
    search = FindFirstFileW(fs_wide(pattern), &found);
    if (search == INVALID_HANDLE_VALUE) {
        DWORD code = GetLastError();
        if (code == ERROR_FILE_NOT_FOUND) {
            return 0;
        }
        fs_from_win32(code);
        return -1;
    }
    do {
        fs_add_entry(fs_narrow(found.cFileName));
    } while (FindNextFileW(search, &found));
    FindClose(search);
    return fs_entry_count;
#else
    DIR *dir;
    struct dirent *entry;
    fs_failed(0, "");
    fs_entry_count = 0;
    errno = 0;
    dir = opendir(name);
    if (dir == NULL) {
        fs_from_errno(errno);
        return -1;
    }
    while ((entry = readdir(dir)) != NULL) {
        fs_add_entry(entry->d_name);
    }
    closedir(dir);
    return fs_entry_count;
#endif
}

const char *fs_host_entry(int i)
{
    return i >= 0 && i < fs_entry_count ? fs_entries[i] : "";
}

/* Keeps the failure of a call that answers 0 where it worked. */
static void fs_checked(int status)
{
    if (status != 0) {
        fs_from_errno(errno);
    }
}

void fs_host_create_dir(const char *name)
{
    fs_failed(0, "");
#ifdef _WIN32
    fs_checked(_wmkdir(fs_wide(name)));
#else
    fs_checked(mkdir(name, 0777));
#endif
}

void fs_host_remove_file(const char *name)
{
    fs_failed(0, "");
#ifdef _WIN32
    if (!DeleteFileW(fs_wide(name))) {
        fs_from_win32(GetLastError());
    }
#else
    fs_checked(unlink(name));
#endif
}

void fs_host_remove_dir(const char *name)
{
    fs_failed(0, "");
#ifdef _WIN32
    if (!RemoveDirectoryW(fs_wide(name))) {
        fs_from_win32(GetLastError());
    }
#else
    fs_checked(rmdir(name));
#endif
}

void fs_host_rename(const char *source, const char *dest)
{
    fs_failed(0, "");
#ifdef _WIN32
    if (!MoveFileExW(fs_wide(source), fs_wide(dest), MOVEFILE_REPLACE_EXISTING)) {
        fs_from_win32(GetLastError());
    }
#else
    fs_checked(rename(source, dest));
#endif
}

int fs_host_copy_file(const char *source, const char *dest)
{
    FILE *reading;
    FILE *writing;
    char block[16384];
    size_t got;
    int side = 0;
    fs_failed(0, "");
    reading = fs_fopen(source, "rb");
    if (reading == NULL) {
        fs_from_errno(errno);
        return 1;
    }
    writing = fs_fopen(dest, "wb");
    if (writing == NULL) {
        fs_from_errno(errno);
        fclose(reading);
        return 2;
    }
    while ((got = fread(block, 1, sizeof block, reading)) > 0) {
        if (fwrite(block, 1, got, writing) != got) {
            fs_from_errno(errno);
            side = 2;
            break;
        }
    }
    if (side == 0 && ferror(reading)) {
        fs_from_errno(errno);
        side = 1;
    }
    fclose(reading);
    if (fclose(writing) != 0 && side == 0) {
        fs_from_errno(errno);
        side = 2;
    }
    return side;
}

/* The directory for temporary files, without a separator at its end. */
const char *fs_host_temp_dir(void)
{
#ifdef _WIN32
    wchar_t buffer[MAX_PATH + 2];
    DWORD n = GetTempPathW(MAX_PATH + 1, buffer);
    if (n == 0 || n > MAX_PATH + 1) {
        return "";
    }
    while (n > 3 && (buffer[n - 1] == L'\\' || buffer[n - 1] == L'/')) {
        buffer[--n] = 0;
    }
    return fs_narrow(buffer);
#else
    const char *names[3];
    const char *dir = "/tmp";
    size_t length;
    int i;
    names[0] = "TMPDIR";
    names[1] = "TEMP";
    names[2] = "TMP";
    for (i = 0; i < 3; i++) {
        const char *value = getenv(names[i]);
        if (value != NULL && value[0] != '\0') {
            dir = value;
            break;
        }
    }
    length = strlen(dir);
    while (length > 1 && dir[length - 1] == '/') {
        length--;
    }
    return fs_copy(dir, length);
#endif
}

const char *fs_host_make_temp(const char *prefix, bool dir)
{
    const char *base = fs_host_temp_dir();
    size_t length = strlen(base) + 1 + strlen(prefix) + 6;
    char *made = (char *)PYK_ALLOC(length + 1);
    fs_failed(0, "");
#ifdef _WIN32
    {
        static unsigned long seed = 0;
        int tries;
        if (seed == 0) {
            seed = (unsigned long)GetTickCount() ^ (unsigned long)GetCurrentProcessId();
        }
        for (tries = 0; tries < 100; tries++) {
            seed = seed * 1103515245UL + 12345UL;
            sprintf(made, "%s\\%s%06lx", base, prefix, (seed >> 8) & 0xFFFFFFUL);
            if (dir) {
                if (CreateDirectoryW(fs_wide(made), NULL)) {
                    return made;
                }
                fs_from_win32(GetLastError());
            } else {
                int fd = _wopen(fs_wide(made), _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE);
                if (fd >= 0) {
                    _close(fd);
                    return made;
                }
                fs_from_errno(errno);
            }
            if (fs_error != 7) {
                break;
            }
        }
        return "";
    }
#else
    sprintf(made, "%s/%sXXXXXX", base, prefix);
    if (dir) {
        if (mkdtemp(made) == NULL) {
            fs_from_errno(errno);
            return "";
        }
    } else {
        int fd = mkstemp(made);
        if (fd < 0) {
            fs_from_errno(errno);
            return "";
        }
        close(fd);
    }
    return made;
#endif
}

const char *fs_host_canonical(const char *name)
{
#ifdef _WIN32
    HANDLE handle;
    wchar_t buffer[32768];
    DWORD n;
    const wchar_t *start = buffer;
    fs_failed(0, "");
    handle = CreateFileW(fs_wide(name), 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                         NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (handle == INVALID_HANDLE_VALUE) {
        fs_from_win32(GetLastError());
        return "";
    }
    n = GetFinalPathNameByHandleW(handle, buffer, 32767, 0);
    CloseHandle(handle);
    if (n == 0 || n >= 32767) {
        fs_from_win32(GetLastError());
        return "";
    }
    /* The answer starts \\?\ -- or \\?\UNC\ for a share -- which no
       other part of the program writes. */
    if (wcsncmp(buffer, L"\\\\?\\UNC\\", 8) == 0) {
        buffer[6] = L'\\';
        start = buffer + 6;
    } else if (wcsncmp(buffer, L"\\\\?\\", 4) == 0) {
        start = buffer + 4;
    }
    return fs_narrow(start);
#else
    char *found;
    const char *out;
    fs_failed(0, "");
    found = realpath(name, NULL);
    if (found == NULL) {
        fs_from_errno(errno);
        return "";
    }
    out = fs_copy(found, strlen(found));
    free(found);
    return out;
#endif
}

void fs_host_set_readonly(const char *name, bool flag)
{
#ifdef _WIN32
    wchar_t *wide = fs_wide(name);
    DWORD attributes;
    fs_failed(0, "");
    attributes = GetFileAttributesW(wide);
    if (attributes == INVALID_FILE_ATTRIBUTES) {
        fs_from_win32(GetLastError());
        return;
    }
    attributes = flag ? (attributes | FILE_ATTRIBUTE_READONLY) : (attributes & ~(DWORD)FILE_ATTRIBUTE_READONLY);
    if (!SetFileAttributesW(wide, attributes)) {
        fs_from_win32(GetLastError());
    }
#else
    struct stat found;
    fs_failed(0, "");
    if (stat(name, &found) != 0) {
        fs_from_errno(errno);
        return;
    }
    fs_checked(chmod(name, flag ? (found.st_mode & 07777 & ~0222) : ((found.st_mode & 07777) | 0200)));
#endif
}

const char *fs_host_read_link(const char *name)
{
#ifdef _WIN32
    (void)name;
    fs_failed(6, "reading a symbolic link is not supported by the C targets on Windows");
    return "";
#else
    size_t size = 256;
    fs_failed(0, "");
    for (;;) {
        char *buffer = (char *)PYK_ALLOC(size);
        ssize_t got = readlink(name, buffer, size);
        if (got < 0) {
            fs_from_errno(errno);
            return "";
        }
        if ((size_t)got < size) {
            buffer[got] = '\0';
            return buffer;
        }
        size *= 2;
    }
#endif
}

void fs_host_symlink(const char *target, const char *link)
{
    fs_failed(0, "");
#ifdef _WIN32
    {
        /* A link to a directory is made as one; and without the right to
           make links, Windows 10's developer mode allows it anyway. */
        DWORD flags = 0x2; /* SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE */
        DWORD attributes = GetFileAttributesW(fs_wide(target));
        if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY)) {
            flags |= 0x1; /* SYMBOLIC_LINK_FLAG_DIRECTORY */
        }
        if (!CreateSymbolicLinkW(fs_wide(link), fs_wide(target), flags)) {
            fs_from_win32(GetLastError());
        }
    }
#else
    fs_checked(symlink(target, link));
#endif
}

/* --- open files ---

   Each open file is a node of a list, under a number never given out
   twice. A reader reads a block of bytes at a time into `pending`, and
   gives out what is from `start` to `length`. Lines are found by their
   newline byte, which is never part of a longer UTF-8 character, and
   each piece given out is checked to be UTF-8. */

struct fs_file {
    int number;
    FILE *handle;
    bool reading;
    char *pending;
    size_t start;
    size_t length;
    size_t room;
    bool ended;
    struct fs_file *next;
};

static struct fs_file *fs_files = NULL;
static int fs_next_number = 1;

int fs_host_open(const char *name, int mode)
{
    FILE *handle;
    struct fs_file *file;
    fs_failed(0, "");
    errno = 0;
    handle = fs_fopen(name, mode == 0 ? "rb" : mode == 1 ? "wb" : "ab");
    if (handle == NULL) {
        fs_from_errno(errno);
        return -1;
    }
    file = (struct fs_file *)malloc(sizeof *file);
    file->number = fs_next_number++;
    file->handle = handle;
    file->reading = mode == 0;
    file->pending = NULL;
    file->start = 0;
    file->length = 0;
    file->room = 0;
    file->ended = false;
    file->next = fs_files;
    fs_files = file;
    return file->number;
}

static struct fs_file *fs_find(int number)
{
    struct fs_file *file;
    for (file = fs_files; file != NULL; file = file->next) {
        if (file->number == number) {
            return file;
        }
    }
    fs_failed(10, "the file is closed");
    return NULL;
}

static struct fs_file *fs_reader(int number)
{
    struct fs_file *file;
    fs_failed(0, "");
    file = fs_find(number);
    if (file != NULL && !file->reading) {
        fs_failed(6, "the file is not open for reading");
        return NULL;
    }
    return file;
}

/* Reads one more block into `pending`, keeping what is not yet given
   out; false at the end, or where reading fails, which fs_error then
   says. */
static bool fs_fill(struct fs_file *file)
{
    size_t got;
    if (file->ended) {
        return false;
    }
    if (file->start > 0) {
        memmove(file->pending, file->pending + file->start, file->length - file->start);
        file->length -= file->start;
        file->start = 0;
    }
    if (file->room - file->length < 16384) {
        file->room = file->room == 0 ? 65536 : file->room * 2;
        file->pending = (char *)realloc(file->pending, file->room);
    }
    got = fread(file->pending + file->length, 1, file->room - file->length, file->handle);
    if (got == 0) {
        if (ferror(file->handle)) {
            fs_from_errno(errno);
        }
        file->ended = true;
        return false;
    }
    file->length += got;
    return true;
}

/* The bytes from `from` to `to` of a reader's pending text, as a String
   of their own; "" and kind 4 where they are not UTF-8. */
static const char *fs_given(struct fs_file *file, size_t from, size_t to)
{
    if (!fs_valid_utf8((const unsigned char *)file->pending + from, to - from)) {
        fs_failed(4, "not UTF-8");
        return "";
    }
    return fs_copy(file->pending + from, to - from);
}

const char *fs_host_read_line(int number)
{
    struct fs_file *file = fs_reader(number);
    size_t searched = 0;
    size_t at;
    size_t stop;
    const char *line;
    if (file == NULL) {
        return "";
    }
    for (;;) {
        char *newline = NULL;
        if (file->length > file->start + searched) {
            newline = (char *)memchr(file->pending + file->start + searched, '\n',
                                     file->length - file->start - searched);
        }
        if (newline != NULL) {
            at = (size_t)(newline - file->pending);
            break;
        }
        searched = file->length - file->start;
        if (!fs_fill(file)) {
            at = file->length;
            break;
        }
    }
    if (fs_error != 0) {
        return "";
    }
    if (file->start >= file->length) {
        fs_failed(11, "the end of the file");
        return "";
    }
    stop = at;
    if (stop > file->start && file->pending[stop - 1] == '\r') {
        stop--;
    }
    line = fs_given(file, file->start, stop);
    file->start = at < file->length ? at + 1 : at;
    return line;
}

/* Where the `count`th character from `from` ends, counting the bytes
   that start a character; `length` where there are fewer. */
static size_t fs_after_characters(const char *text, size_t from, size_t length, int count)
{
    int seen = 0;
    size_t k;
    for (k = from; k < length; k++) {
        if ((text[k] & 0xC0) != 0x80) {
            if (seen == count) {
                return k;
            }
            seen++;
        }
    }
    return length;
}

const char *fs_host_read_chars(int number, int count)
{
    struct fs_file *file = fs_reader(number);
    size_t stop;
    const char *text;
    if (file == NULL) {
        return "";
    }
    while (count < 0 || fs_after_characters(file->pending, file->start, file->length, count) >= file->length) {
        if (!fs_fill(file)) {
            break;
        }
    }
    if (fs_error != 0) {
        return "";
    }
    stop = count < 0 ? file->length : fs_after_characters(file->pending, file->start, file->length, count);
    text = fs_given(file, file->start, stop);
    file->start = stop;
    return text;
}

bool fs_host_at_end(int number)
{
    struct fs_file *file;
    fs_failed(0, "");
    file = fs_find(number);
    if (file == NULL || !file->reading) {
        return true;
    }
    return file->start >= file->length && !fs_fill(file);
}

void fs_host_write_to(int number, const char *text)
{
    struct fs_file *file;
    fs_failed(0, "");
    file = fs_find(number);
    if (file == NULL) {
        return;
    }
    if (file->reading) {
        fs_failed(6, "the file is not open for writing");
        return;
    }
    if (fputs(text, file->handle) == EOF) {
        fs_from_errno(errno);
    }
}

void fs_host_flush(int number)
{
    struct fs_file *file;
    fs_failed(0, "");
    file = fs_find(number);
    if (file != NULL && fflush(file->handle) != 0) {
        fs_from_errno(errno);
    }
}

void fs_host_close(int number)
{
    struct fs_file **link;
    fs_failed(0, "");
    for (link = &fs_files; *link != NULL; link = &(*link)->next) {
        if ((*link)->number == number) {
            struct fs_file *file = *link;
            *link = file->next;
            if (fclose(file->handle) != 0 && !file->reading) {
                fs_from_errno(errno);
            }
            free(file->pending);
            free(file);
            return;
        }
    }
    fs_failed(10, "the file is closed");
}
