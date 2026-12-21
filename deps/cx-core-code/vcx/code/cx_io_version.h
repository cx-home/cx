// cx_io_version.h — the local carrier's version token of cx-stdlib/io
// (io.md "Addresses"; https://github.com/cx-home/cx-private/issues/2125):
// the modification time in nanoseconds, read with lstat's sibling stat(2).
#ifndef CX_IO_VERSION_H
#define CX_IO_VERSION_H
#include <sys/stat.h>

// cx_io_mtime_ns answers the file's mtime in nanoseconds since the epoch, or
// -1 when stat fails (errno is left set).
static long long cx_io_mtime_ns(const char* p) {
	struct stat st;
	if (stat(p, &st) != 0) {
		return -1;
	}
#if defined(__APPLE__)
	return (long long)st.st_mtimespec.tv_sec * 1000000000LL + (long long)st.st_mtimespec.tv_nsec;
#elif defined(_WIN32)
	return (long long)st.st_mtime * 1000000000LL;
#else
	return (long long)st.st_mtim.tv_sec * 1000000000LL + (long long)st.st_mtim.tv_nsec;
#endif
}
#endif
