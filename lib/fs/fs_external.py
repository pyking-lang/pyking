# The Python implementation of the names declared in fs_external.pyk.
# Text is read and written as UTF-8 on every target, so one program
# moves the same bytes whichever one compiled it: read as bytes and
# decoded strictly, written with no newline translated.
#
# The last call's failure is kept as fs_external.pyk numbers it, and
# fs.pyk reads it back through host_error and host_error_text.

import errno as _errno
import os as _os
import shutil as _shutil
import stat as _stat
import tempfile as _tempfile

_error = 0
_error_text = ""


def _failed(kind, text):
    global _error, _error_text
    _error = kind
    _error_text = text


def _kind(problem):
    if isinstance(problem, FileNotFoundError):
        return 1
    if isinstance(problem, PermissionError):
        return 2
    if isinstance(problem, IsADirectoryError):
        return 3
    if isinstance(problem, FileExistsError):
        return 7
    if isinstance(problem, NotADirectoryError):
        return 8
    if problem.errno == _errno.ENOTEMPTY:
        return 9
    if problem.errno == _errno.EXDEV:
        return 12
    return 6


def _from_host(problem):
    _failed(_kind(problem), problem.strerror or str(problem))


def _decoded(data):
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        _failed(4, "not UTF-8")
        return ""


# --- whole files ---


def host_read(name):
    _failed(0, "")
    try:
        with open(name, "rb") as handle:
            data = handle.read()
    except OSError as problem:
        _from_host(problem)
        return ""
    return _decoded(data)


def _put(name, text, mode):
    _failed(0, "")
    try:
        with open(name, mode, encoding="utf-8", newline="") as handle:
            handle.write(text)
    except OSError as problem:
        _from_host(problem)


def host_write(name, text):
    _put(name, text, "w")


def host_append(name, text):
    _put(name, text, "a")


def host_create_new(name, text):
    _put(name, text, "x")


def host_error():
    return _error


def host_error_text():
    return _error_text


def exists(name):
    return _os.path.isfile(name)


# --- what is at a path ---

_stat_size = 0
_stat_modified = 0
_stat_readonly = False


def host_stat(name, follow):
    global _stat_size, _stat_modified, _stat_readonly
    _failed(0, "")
    try:
        found = _os.stat(name) if follow else _os.lstat(name)
    except OSError as problem:
        _from_host(problem)
        return -1
    mode = found.st_mode
    _stat_modified = int(found.st_mtime)
    _stat_readonly = (mode & 0o222) == 0
    if _stat.S_ISLNK(mode):
        kind = 3
    elif _stat.S_ISDIR(mode):
        kind = 2
    elif _stat.S_ISREG(mode):
        kind = 1
    else:
        kind = 4
    _stat_size = 0 if kind == 2 else found.st_size
    return kind


def host_size():
    return _stat_size


def host_modified():
    return _stat_modified


def host_readonly():
    return _stat_readonly


# --- directories ---

_entries = []


def host_list(name):
    global _entries
    _failed(0, "")
    try:
        _entries = _os.listdir(name)
    except OSError as problem:
        _from_host(problem)
        _entries = []
        return -1
    return len(_entries)


def host_entry(i):
    return _entries[i]


def _act(action, *names):
    _failed(0, "")
    try:
        action(*names)
    except OSError as problem:
        _from_host(problem)


def host_create_dir(name):
    _act(_os.mkdir, name)


def host_remove_file(name):
    _act(_os.remove, name)


def host_remove_dir(name):
    _act(_os.rmdir, name)


def host_rename(source, dest):
    _act(_os.replace, source, dest)


def host_copy_file(source, dest):
    _failed(0, "")
    try:
        reading = open(source, "rb")
    except OSError as problem:
        _from_host(problem)
        return 1
    with reading:
        try:
            with open(dest, "wb") as writing:
                _shutil.copyfileobj(reading, writing)
        except OSError as problem:
            _from_host(problem)
            return 2
    return 0


def host_temp_dir():
    return _tempfile.gettempdir()


def host_make_temp(prefix, dir):
    _failed(0, "")
    try:
        if dir:
            return _tempfile.mkdtemp(prefix=prefix)
        handle, made = _tempfile.mkstemp(prefix=prefix)
        _os.close(handle)
        return made
    except OSError as problem:
        _from_host(problem)
        return ""


def host_canonical(name):
    _failed(0, "")
    try:
        return _os.path.realpath(name, strict=True)
    except OSError as problem:
        _from_host(problem)
        return ""


def host_set_readonly(name, flag):
    _failed(0, "")
    try:
        mode = _stat.S_IMODE(_os.stat(name).st_mode)
        _os.chmod(name, mode & ~0o222 if flag else mode | _stat.S_IWUSR)
    except OSError as problem:
        _from_host(problem)


def host_read_link(name):
    _failed(0, "")
    try:
        return _os.readlink(name)
    except OSError as problem:
        _from_host(problem)
        return ""


def host_symlink(target, link):
    _act(_os.symlink, target, link)


# --- open files ---
#
# A reader keeps what it has read and not yet given out in `pending`,
# text already decoded: the file is opened in text mode, strictly UTF-8,
# with no newline translated, and read a block at a time.


class _Open:
    def __init__(self, handle, reading):
        self.handle = handle
        self.reading = reading
        self.pending = ""
        self.ended = False


_open = {}
_next_number = 1


def host_open(name, mode):
    global _next_number
    _failed(0, "")
    try:
        if mode == 0:
            handle = open(name, "r", encoding="utf-8", errors="strict", newline="")
        else:
            handle = open(name, "w" if mode == 1 else "a", encoding="utf-8", newline="")
    except OSError as problem:
        _from_host(problem)
        return -1
    number = _next_number
    _next_number += 1
    _open[number] = _Open(handle, mode == 0)
    return number


def _find(number):
    found = _open.get(number)
    if found is None:
        _failed(10, "the file is closed")
    return found


def _fill(found):
    """Reads one more block into `pending`; false at the end, or where
    reading fails, which `host_error` then says."""
    if found.ended:
        return False
    try:
        block = found.handle.read(65536)
    except UnicodeDecodeError:
        _failed(4, "not UTF-8")
        found.ended = True
        return False
    except OSError as problem:
        _from_host(problem)
        found.ended = True
        return False
    if block == "":
        found.ended = True
        return False
    found.pending += block
    return True


def host_read_line(number):
    _failed(0, "")
    found = _find(number)
    if found is None or not found.reading:
        if found is not None:
            _failed(6, "the file is not open for reading")
        return ""
    while "\n" not in found.pending and _fill(found):
        pass
    if _error != 0:
        return ""
    if found.pending == "":
        _failed(11, "the end of the file")
        return ""
    at = found.pending.find("\n")
    if at < 0:
        line, found.pending = found.pending, ""
    else:
        line, found.pending = found.pending[:at], found.pending[at + 1:]
    return line[:-1] if line.endswith("\r") else line


def host_read_chars(number, count):
    _failed(0, "")
    found = _find(number)
    if found is None or not found.reading:
        if found is not None:
            _failed(6, "the file is not open for reading")
        return ""
    while (count < 0 or len(found.pending) < count) and _fill(found):
        pass
    if _error != 0:
        return ""
    if count < 0:
        count = len(found.pending)
    text, found.pending = found.pending[:count], found.pending[count:]
    return text


def host_at_end(number):
    _failed(0, "")
    found = _find(number)
    if found is None or not found.reading:
        return True
    return found.pending == "" and not _fill(found)


def host_write_to(number, text):
    _failed(0, "")
    found = _find(number)
    if found is None:
        return
    if found.reading:
        _failed(6, "the file is not open for writing")
        return
    try:
        found.handle.write(text)
    except OSError as problem:
        _from_host(problem)


def host_flush(number):
    _failed(0, "")
    found = _find(number)
    if found is None:
        return
    try:
        found.handle.flush()
    except OSError as problem:
        _from_host(problem)


def host_close(number):
    _failed(0, "")
    found = _find(number)
    if found is None:
        return
    del _open[number]
    try:
        found.handle.close()
    except OSError as problem:
        _from_host(problem)
