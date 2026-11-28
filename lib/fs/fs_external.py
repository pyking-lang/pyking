# The Python implementation of the names declared in fs_external.pyk.
# Text is read and written as UTF-8 on every target, so one program
# moves the same bytes whichever one compiled it: read as bytes and
# decoded strictly, written with no newline translated.
#
# The last call's failure is kept as fs_external.pyk numbers it, and
# fs.pyk reads it back through host_error and host_error_text.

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
    return 6


def host_read(filename):
    _failed(0, "")
    try:
        with open(filename, "rb") as handle:
            data = handle.read()
    except OSError as problem:
        _failed(_kind(problem), problem.strerror or str(problem))
        return ""
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        _failed(4, "not UTF-8")
        return ""


def host_write(filename, text):
    _failed(0, "")
    try:
        with open(filename, "w", encoding="utf-8", newline="") as handle:
            handle.write(text)
    except OSError as problem:
        _failed(_kind(problem), problem.strerror or str(problem))


def host_error():
    return _error


def host_error_text():
    return _error_text


def exists(filename):
    import os.path

    return os.path.isfile(filename)
