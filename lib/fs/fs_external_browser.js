// The JavaScript implementation of the names declared in
// fs_external.pyk, for web and iweb -- the browser environment. A page
// has no filesystem, so reading and writing fail as kind 5,
// Unsupported, which fs.pyk answers its defaults for, and `exists`
// answers that nothing is there. The console says so too, for a
// program that does not look at what failed.

function unsupported(name) {
  console.log(`fs.${name}: the filesystem is not supported in a browser`);
}

export function host_read(filename) {
  unsupported("read_text");
  return "";
}

export function host_write(filename, text) {
  unsupported("write_text");
}

export function host_error() {
  return 5;
}

export function host_error_text() {
  return "the filesystem is not supported in a browser";
}

export function exists(filename) {
  unsupported("exists");
  return false;
}
