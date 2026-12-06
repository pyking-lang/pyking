// The JavaScript implementation of the names declared in
// fs_external.pyk, for web and iweb -- the browser environment. A page
// has no filesystem, so every call fails as kind 5, Unsupported, which
// fs.pyk answers its defaults for, and `exists` and the `is_`
// functions answer that nothing is there. The console says so too, for
// a program that does not look at what failed, once per operation.

const said = new Set();

function unsupported(name) {
  if (!said.has(name)) {
    said.add(name);
    console.log(`fs.${name}: the filesystem is not supported in a browser`);
  }
}

export function host_read(name) {
  unsupported("read_text");
  return "";
}

export function host_write(name, text) {
  unsupported("write_text");
}

export function host_append(name, text) {
  unsupported("append_text");
}

export function host_create_new(name, text) {
  unsupported("create_new");
}

export function host_error() {
  return 5;
}

export function host_error_text() {
  return "the filesystem is not supported in a browser";
}

export function exists(name) {
  unsupported("exists");
  return false;
}

export function host_stat(name, follow) {
  return -1;
}

export function host_size() {
  return 0;
}

export function host_modified() {
  return 0;
}

export function host_readonly() {
  return false;
}

export function host_list(name) {
  unsupported("list_dir");
  return -1;
}

export function host_entry(i) {
  return "";
}

export function host_create_dir(name) {
  unsupported("create_dir");
}

export function host_remove_file(name) {
  unsupported("remove_file");
}

export function host_remove_dir(name) {
  unsupported("remove_dir");
}

export function host_rename(source, dest) {
  unsupported("rename");
}

export function host_copy_file(source, dest) {
  unsupported("copy_file");
  return 1;
}

export function host_temp_dir() {
  return "";
}

export function host_make_temp(prefix, dir) {
  unsupported(dir ? "make_temp_dir" : "make_temp_file");
  return "";
}

export function host_canonical(name) {
  unsupported("canonical");
  return "";
}

export function host_set_readonly(name, flag) {
  unsupported("set_readonly");
}

export function host_read_link(name) {
  unsupported("read_link");
  return "";
}

export function host_symlink(target, link) {
  unsupported("symlink");
}

export function host_open(name, mode) {
  unsupported(mode === 0 ? "with_reader" : "with_writer");
  return -1;
}

export function host_read_line(number) {
  return "";
}

export function host_read_chars(number, count) {
  return "";
}

export function host_at_end(number) {
  return true;
}

export function host_write_to(number, text) {}

export function host_flush(number) {}

export function host_close(number) {}
