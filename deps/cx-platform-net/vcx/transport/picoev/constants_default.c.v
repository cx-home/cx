module picoev

// max_fds is the maximum number of file descriptors that can be managed: an
// accepted socket whose fd is at or above it is closed unanswered, so it bounds
// a server's concurrent connections. It was 1024, which capped `$http:serve` at
// about a thousand connections whatever max-connections or RLIMIT_NOFILE said
// (cx-private#1880). The per-fd tables it sizes cost a pointer and two ints per
// slot (about 1.5 MiB a reactor); a slot's Target, request buffer and response
// buffer are allocated when its fd is first used, and nothing iterates it on the
// kqueue / epoll loops.
pub const max_fds = 65536
