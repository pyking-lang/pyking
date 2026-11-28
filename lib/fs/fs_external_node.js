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
import { existsSync, readFileSync, statSync, writeFileSync } from "node:fs";

let error = 0;
let errorText = "";

function failed(kind, text) {
  error = kind;
  errorText = text;
}

const kinds = { ENOENT: 1, EACCES: 2, EPERM: 2, EISDIR: 3, EEXIST: 7, ENOTDIR: 8, ENOTEMPTY: 9 };

function fromHost(problem) {
  failed(kinds[problem.code] ?? 6, problem.message);
}

export function host_read(filename) {
  failed(0, "");
  let bytes;
  try {
    bytes = readFileSync(filename);
  } catch (problem) {
    fromHost(problem);
    return "";
  }
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch (problem) {
    failed(4, "not UTF-8");
    return "";
  }
}

export function host_write(filename, text) {
  failed(0, "");
  try {
    writeFileSync(filename, text, "utf8");
  } catch (problem) {
    fromHost(problem);
  }
}

export function host_error() {
  return error;
}

export function host_error_text() {
  return errorText;
}

export function exists(filename) {
  return existsSync(filename) && statSync(filename).isFile();
}
