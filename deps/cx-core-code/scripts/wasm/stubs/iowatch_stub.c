/* WASM stub: the cx_iowatch_* inotify shim (vcx/code/cx_iowatch_linux.c).
 * The wasm build compiles with `-os linux`, so stdlib_iowatch_linux.c.v's
 * extern decls + watcher fns are emitted — but the real shim's bodies are
 * `#if defined(__linux__)`-guarded and emcc provides no inotify, leaving
 * the symbols undefined at link (cx #329 wasm revival). Behaviour: init
 * and every descriptor-producing call fail (-1), so `[$io:watch]` errors
 * cleanly at open; the event-decoding accessors are unreachable after a
 * failed init and return zero values. The playground surface never
 * watches a filesystem. */
#include <stdint.h>
#include <stddef.h>

int cx_iowatch_init(void) {
  return -1;
}

int cx_iowatch_add(int fd, const char* path) {
  (void)fd;
  (void)path;
  return -1;
}

int cx_iowatch_pipe(int* rw) {
  (void)rw;
  return -1;
}

void cx_iowatch_wake(int wfd) {
  (void)wfd;
}

void cx_iowatch_close_fd(int fd) {
  (void)fd;
}

int64_t cx_iowatch_wait(int ifd, int wfd, void* buf, uint64_t buflen) {
  (void)ifd;
  (void)wfd;
  (void)buf;
  (void)buflen;
  return -1;
}

int cx_iowatch_evt_wd(void* buf, int off) {
  (void)buf;
  (void)off;
  return 0;
}

uint32_t cx_iowatch_evt_mask(void* buf, int off) {
  (void)buf;
  (void)off;
  return 0;
}

uint32_t cx_iowatch_evt_len(void* buf, int off) {
  (void)buf;
  (void)off;
  return 0;
}

const char* cx_iowatch_evt_name(void* buf, int off) {
  (void)buf;
  (void)off;
  return "";
}

int cx_iowatch_evt_size(void* buf, int off) {
  (void)buf;
  (void)off;
  return 0;
}

int cx_iowatch_op(uint32_t mask) {
  (void)mask;
  return 0;
}

int cx_iowatch_isdir(uint32_t mask) {
  (void)mask;
  return 0;
}

int cx_iowatch_ignored(uint32_t mask) {
  (void)mask;
  return 1;
}
