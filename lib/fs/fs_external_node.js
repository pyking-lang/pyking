// The JavaScript implementation of the names declared in
// fs_external.pyk, for node. An ES module, like every external
// implementation the JavaScript targets import. A browser has no
// filesystem: fs_external_browser.js beside this one is what web and
// iweb use, and says so.
//
// Text is read as bytes and decoded strictly, so a file that is not
// UTF-8 fails here as it does on every other target, rather than being
// mended with replacement characters. The last call's failure is kept
// as fs_external.pyk numbers it.
import {
  chmodSync,
  closeSync,
  copyFileSync,
  existsSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  readlinkSync,
  realpathSync,
  renameSync,
  rmdirSync,
  statSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

let error = 0;
let errorText = "";

function failed(kind, text) {
  error = kind;
  errorText = text;
}

const kinds = {
  ENOENT: 1,
  EACCES: 2,
  EPERM: 2,
  EISDIR: 3,
  EEXIST: 7,
  ENOTDIR: 8,
  ENOTEMPTY: 9,
  EXDEV: 12,
};

// The words the other targets' C libraries use, for node's codes: its
// own messages name the call and the path as well.
const words = {
  ENOENT: "No such file or directory",
  EACCES: "Permission denied",
  EPERM: "Operation not permitted",
  EISDIR: "Is a directory",
  EEXIST: "File exists",
  ENOTDIR: "Not a directory",
  ENOTEMPTY: "Directory not empty",
  EXDEV: "Invalid cross-device link",
};

function fromHost(problem) {
  failed(kinds[problem.code] ?? 6, words[problem.code] ?? problem.message);
}

function decoded(bytes) {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch (problem) {
    failed(4, "not UTF-8");
    return "";
  }
}

// Runs `action`, keeping its failure; answers what it answered, or
// `otherwise` where it failed.
function attempt(action, otherwise) {
  failed(0, "");
  try {
    return action();
  } catch (problem) {
    fromHost(problem);
    return otherwise;
  }
}

// --- whole files ---

export function host_read(name) {
  failed(0, "");
  let bytes;
  try {
    bytes = readFileSync(name);
  } catch (problem) {
    fromHost(problem);
    return "";
  }
  return decoded(bytes);
}

export function host_write(name, text) {
  attempt(() => writeFileSync(name, text, "utf8"), undefined);
}

export function host_append(name, text) {
  attempt(() => writeFileSync(name, text, { encoding: "utf8", flag: "a" }), undefined);
}

export function host_create_new(name, text) {
  attempt(() => writeFileSync(name, text, { encoding: "utf8", flag: "wx" }), undefined);
}

export function host_error() {
  return error;
}

export function host_error_text() {
  return errorText;
}

export function exists(name) {
  return existsSync(name) && statSync(name).isFile();
}

// --- what is at a path ---

let statSize = 0;
let statModified = 0;
let statReadonly = false;

export function host_stat(name, follow) {
  const found = attempt(() => (follow ? statSync(name) : lstatSync(name)), null);
  if (found === null) {
    return -1;
  }
  statModified = Math.floor(found.mtimeMs / 1000);
  statReadonly = (found.mode & 0o222) === 0;
  const kind = found.isSymbolicLink() ? 3 : found.isDirectory() ? 2 : found.isFile() ? 1 : 4;
  statSize = kind === 2 ? 0 : found.size;
  return kind;
}

export function host_size() {
  return statSize;
}

export function host_modified() {
  return statModified;
}

export function host_readonly() {
  return statReadonly;
}

// --- directories ---

let entries = [];

export function host_list(name) {
  entries = attempt(() => readdirSync(name), null);
  if (entries === null) {
    entries = [];
    return -1;
  }
  return entries.length;
}

export function host_entry(i) {
  return entries[i];
}

export function host_create_dir(name) {
  attempt(() => mkdirSync(name), undefined);
}

export function host_remove_file(name) {
  attempt(() => unlinkSync(name), undefined);
}

export function host_remove_dir(name) {
  attempt(() => rmdirSync(name), undefined);
}

export function host_rename(source, dest) {
  attempt(() => renameSync(source, dest), undefined);
}

// Which side failed is told by opening the source first.
export function host_copy_file(source, dest) {
  failed(0, "");
  try {
    closeSync(openSync(source, "r"));
  } catch (problem) {
    fromHost(problem);
    return 1;
  }
  try {
    copyFileSync(source, dest);
  } catch (problem) {
    fromHost(problem);
    return 2;
  }
  return 0;
}

export function host_temp_dir() {
  return tmpdir();
}

export function host_make_temp(prefix, dir) {
  failed(0, "");
  if (dir) {
    return attempt(() => mkdtempSync(join(tmpdir(), prefix)), "");
  }
  // node has no mkstemp: a random name, claimed with `wx`, which fails
  // where the name is taken, until one is not.
  for (let tries = 0; tries < 100; tries++) {
    const name = join(tmpdir(), prefix + Math.random().toString(36).slice(2, 10));
    try {
      closeSync(openSync(name, "wx", 0o600));
      failed(0, "");
      return name;
    } catch (problem) {
      fromHost(problem);
      if (problem.code !== "EEXIST") {
        return "";
      }
    }
  }
  return "";
}

export function host_canonical(name) {
  return attempt(() => realpathSync(name), "");
}

export function host_set_readonly(name, flag) {
  attempt(() => {
    const mode = statSync(name).mode & 0o7777;
    chmodSync(name, flag ? mode & ~0o222 : mode | 0o200);
  }, undefined);
}

export function host_read_link(name) {
  return attempt(() => readlinkSync(name), "");
}

export function host_symlink(target, link) {
  attempt(() => symlinkSync(target, link), undefined);
}

// --- open files ---
//
// node reads a file descriptor a block of bytes at a time. A reader
// keeps what it has decoded and not yet given out in `pending`; the
// decoder is a streaming one, so a character split between two blocks
// is joined, and a strict one, so a byte that is not UTF-8 fails.

const open = new Map();
let nextNumber = 1;

export function host_open(name, mode) {
  const fd = attempt(() => openSync(name, mode === 0 ? "r" : mode === 1 ? "w" : "a"), null);
  if (fd === null) {
    return -1;
  }
  const number = nextNumber++;
  open.set(number, {
    fd,
    reading: mode === 0,
    pending: "",
    ended: false,
    decoder: new TextDecoder("utf-8", { fatal: true }),
  });
  return number;
}

function find(number) {
  const found = open.get(number);
  if (found === undefined) {
    failed(10, "the file is closed");
  }
  return found;
}

const block = Buffer.alloc(65536);

// Reads one more block into `pending`; false at the end, or where
// reading fails, which `error` then says.
function fill(found) {
  if (found.ended) {
    return false;
  }
  let got;
  try {
    got = readSync(found.fd, block, 0, block.length, null);
  } catch (problem) {
    fromHost(problem);
    found.ended = true;
    return false;
  }
  try {
    found.pending += got === 0 ? found.decoder.decode() : found.decoder.decode(block.subarray(0, got), { stream: true });
  } catch (problem) {
    failed(4, "not UTF-8");
    found.ended = true;
    return false;
  }
  if (got === 0) {
    found.ended = true;
    return found.pending !== "";
  }
  return true;
}

function reader(number) {
  failed(0, "");
  const found = find(number);
  if (found !== undefined && !found.reading) {
    failed(6, "the file is not open for reading");
    return undefined;
  }
  return found;
}

export function host_read_line(number) {
  const found = reader(number);
  if (found === undefined) {
    return "";
  }
  while (!found.pending.includes("\n") && fill(found)) {}
  if (error !== 0) {
    return "";
  }
  if (found.pending === "") {
    failed(11, "the end of the file");
    return "";
  }
  const at = found.pending.indexOf("\n");
  let line;
  if (at < 0) {
    line = found.pending;
    found.pending = "";
  } else {
    line = found.pending.slice(0, at);
    found.pending = found.pending.slice(at + 1);
  }
  return line.endsWith("\r") ? line.slice(0, -1) : line;
}

// How many UTF-16 units the first `count` characters of `text` take: a
// character outside the BMP is two.
function unitsFor(text, count) {
  let units = 0;
  for (let seen = 0; seen < count && units < text.length; seen++) {
    const code = text.charCodeAt(units);
    units += code >= 0xd800 && code <= 0xdbff ? 2 : 1;
  }
  return units;
}

function characters(text) {
  let count = 0;
  for (const _ of text) {
    count++;
  }
  return count;
}

export function host_read_chars(number, count) {
  const found = reader(number);
  if (found === undefined) {
    return "";
  }
  while ((count < 0 || characters(found.pending) < count) && fill(found)) {}
  if (error !== 0) {
    return "";
  }
  const units = count < 0 ? found.pending.length : unitsFor(found.pending, count);
  const text = found.pending.slice(0, units);
  found.pending = found.pending.slice(units);
  return text;
}

export function host_at_end(number) {
  failed(0, "");
  const found = find(number);
  if (found === undefined || !found.reading) {
    return true;
  }
  return found.pending === "" && !fill(found);
}

export function host_write_to(number, text) {
  failed(0, "");
  const found = find(number);
  if (found === undefined) {
    return;
  }
  if (found.reading) {
    failed(6, "the file is not open for writing");
    return;
  }
  attempt(() => writeSync(found.fd, text, null, "utf8"), undefined);
}

// writeSync hands each write to the system at once, so there is nothing
// held back; flushing asks the system to put it on the disk.
export function host_flush(number) {
  failed(0, "");
  const found = find(number);
  if (found === undefined) {
    return;
  }
  attempt(() => fsyncSync(found.fd), undefined);
}

export function host_close(number) {
  failed(0, "");
  const found = find(number);
  if (found === undefined) {
    return;
  }
  open.delete(number);
  attempt(() => closeSync(found.fd), undefined);
}
