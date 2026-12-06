// The JavaScript implementation of the names declared in
// sys_external.pyk, for node. A browser has neither arguments nor an
// environment: sys_external_browser.js beside this one is what web
// and iweb use, and says so.
//
// `process.argv` is [node, script, ...arguments], so the program is
// argv[1] and its own arguments start at 2.
//
// A Pyking list and a Pyking tuple are both arrays here, and the value
// formatter walks values rather than reading types, so a list says it
// is one with `pykList` (docs/modules.md, "What may cross the
// boundary").
import { basename, dirname, resolve } from "node:path";

const variables = Object.entries(process.env).map(([name, value]) => [
  name,
  value ?? "",
]);

function asList(items) {
  items.pykList = true;
  return items;
}

export function args() {
  return asList(process.argv.slice(2));
}

export function env() {
  return asList(variables.map((pair) => pair.slice()));
}

export function prog_name() {
  return basename(process.argv[1]);
}

export function prog_path() {
  return dirname(resolve(process.argv[1]));
}

// Leaving by exception rather than process.exit: process.exit may drop
// what is still being written to a pipe, where letting node end on its
// own writes it all out first. The handler is installed by importing
// this module, so only a program that uses `sys` has it; any other
// uncaught error is reported as node would, with status 1.
process.on("uncaughtException", (error) => {
  if (error && error.pykExit !== undefined) {
    process.exitCode = error.pykExit;
    return;
  }
  console.error(error && error.stack ? error.stack : error);
  process.exitCode = 1;
});

export function host_exit(code) {
  const stop = new Error(`exit ${code}`);
  stop.pykExit = code;
  throw stop;
}

const systems = { linux: "linux", darwin: "macos", win32: "windows", freebsd: "freebsd" };

export function os() {
  return systems[process.platform] ?? "unknown";
}

export function current_dir() {
  return process.cwd();
}

// The words the other targets' C libraries use, for node's codes: its
// own messages name the call and both directories.
const words = {
  ENOENT: "No such file or directory",
  ENOTDIR: "Not a directory",
  EACCES: "Permission denied",
  EPERM: "Operation not permitted",
};

// "" where it changed, and the system's words for why not where it did
// not.
export function host_set_current_dir(path) {
  try {
    process.chdir(path);
    return "";
  } catch (problem) {
    return words[problem.code] ?? problem.message;
  }
}
