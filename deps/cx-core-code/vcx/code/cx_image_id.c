// cx_image_id.c — the content identity of the loaded image (executable or
// shared library) whose mapped segments hold a pointer, read from that image's
// own headers in memory (https://github.com/cx-home/cx-core-code/issues/456):
// the Mach-O LC_UUID (ld64 derives it from the output's bytes; a relink of other
// bytes gets another one) or the ELF NT_GNU_BUILD_ID note. 0 bytes answered: the
// image has none (linked -no_uuid / without --build-id), or the platform is
// neither; the caller then keeps nothing by it. It reads load commands and
// program headers only — the header page the loader keeps resident — and no
// symbol table (dladdr would page in __LINKEDIT).
#include <stdint.h>
#include <string.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
static int cx_image_id(const void *p, unsigned char *out, int cap) {
	uintptr_t a = (uintptr_t)p;
	uint32_t n = _dyld_image_count();
	for (uint32_t i = 0; i < n; i++) {
		const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(i);
		if (!h || h->magic != MH_MAGIC_64) continue;
		uintptr_t slide = (uintptr_t)_dyld_get_image_vmaddr_slide(i);
		const unsigned char *c = (const unsigned char *)(h + 1);
		const uint8_t *uuid = 0;
		int in = 0;
		for (uint32_t k = 0; k < h->ncmds; k++) {
			const struct load_command *lc = (const struct load_command *)c;
			if (lc->cmdsize < sizeof *lc) break;
			if (lc->cmd == LC_SEGMENT_64) {
				const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
				uintptr_t s = (uintptr_t)sg->vmaddr + slide;
				if (sg->initprot != 0 && a >= s && a - s < sg->vmsize) in = 1;
			} else if (lc->cmd == LC_UUID) {
				uuid = ((const struct uuid_command *)lc)->uuid;
			}
			c += lc->cmdsize;
		}
		if (in) {
			if (uuid && cap >= 16) {
				memcpy(out, uuid, 16);
				return 16;
			}
			return 0;
		}
	}
	return 0;
}
#elif defined(__linux__) || defined(__FreeBSD__)
#include <link.h>
#include <elf.h>
#ifndef NT_GNU_BUILD_ID
#define NT_GNU_BUILD_ID 3
#endif
struct cx_image_id_q { uintptr_t a; unsigned char *out; int cap; int n; };
static int cx_image_id_cb(struct dl_phdr_info *info, size_t sz, void *data) {
	struct cx_image_id_q *q = (struct cx_image_id_q *)data;
	(void)sz;
	int in = 0;
	for (int i = 0; i < info->dlpi_phnum; i++) {
		const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
		if (ph->p_type == PT_LOAD) {
			uintptr_t s = (uintptr_t)info->dlpi_addr + ph->p_vaddr;
			if (q->a >= s && q->a - s < ph->p_memsz) in = 1;
		}
	}
	if (!in) return 0;
	for (int i = 0; i < info->dlpi_phnum; i++) {
		const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
		if (ph->p_type != PT_NOTE) continue;
		uintptr_t al = ph->p_align == 8 ? 8 : 4;
		const unsigned char *n = (const unsigned char *)((uintptr_t)info->dlpi_addr + ph->p_vaddr);
		const unsigned char *e = n + ph->p_memsz;
		while (n + 12 <= e) {
			uint32_t namesz, descsz, type;
			memcpy(&namesz, n, 4);
			memcpy(&descsz, n + 4, 4);
			memcpy(&type, n + 8, 4);
			const unsigned char *name = n + 12;
			const unsigned char *desc = name + ((namesz + al - 1) & ~(al - 1));
			const unsigned char *next = desc + ((descsz + al - 1) & ~(al - 1));
			if (next > e || next <= n) break;
			if (type == NT_GNU_BUILD_ID && namesz == 4 && memcmp(name, "GNU", 4) == 0
				&& descsz > 0 && (int)descsz <= q->cap) {
				memcpy(q->out, desc, descsz);
				q->n = (int)descsz;
				return 1;
			}
			n = next;
		}
	}
	return 1;
}
static int cx_image_id(const void *p, unsigned char *out, int cap) {
	struct cx_image_id_q q = { (uintptr_t)p, out, cap, 0 };
	if (!p) return 0;
	dl_iterate_phdr(cx_image_id_cb, &q);
	return q.n;
}
#else
static int cx_image_id(const void *p, unsigned char *out, int cap) {
	(void)p; (void)out; (void)cap;
	return 0;
}
#endif
