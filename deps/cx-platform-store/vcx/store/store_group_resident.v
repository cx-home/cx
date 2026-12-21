module store

import os
import cxstore

// store_group_resident.v — the resident log (distributed_store.md §5.2, The
// resident log; cx-private#784 M2). The group log on media keeps every entry
// of a group's history (a backup and a restore replay it from the first), but
// a node keeps only its log's tail in memory: the newest resident_entries
// entries and at most resident_bytes of their data, never an entry its state
// machine has not applied. The prefix it lets go (GrpNode.release) is read
// back from the log when a peer behind it needs those entries (a fetch, sent
// as an ordinary append) or a backup ships them. A read back starts at a
// checkpoint — where the log holds every grp_ckpt_every-th entry's record —
// and takes, index by index, the record whose term the released prefix names
// (GrpNode.runs): an index the log holds more than once (a cut, then a newer
// leader's entry) is the one with the committed entry's term, and the
// committed records of the indexes past a checkpoint follow it in the log.

// the entries a node keeps in memory, and their data at most (8 MiB)
const grp_resident_entries = 4096
const grp_resident_bytes = i64(8) << 20
// the log data a leader keeps past a voter behind it before it compacts past
// that voter (cx-private#2060): 64 MiB, ~100 k entries of a journal group
const grp_keep_bytes = i64(64) << 20

// a checkpoint every 1,024 entries (10,000 for ten million entries)
const grp_ckpt_every = u64(1024)

// what a fetch or a backup's read back reads at a time (4 MiB of records)
const grp_fetch_bytes = 4 << 20

// GrpCkpt — where the log holds entry `index`'s record (its frame's offset)
pub struct GrpCkpt {
pub:
	index u64
	off   i64
}

// note_ckpts records the checkpoints a drain's append wrote (on media now):
// in order per batch entry — a cut drops those at or past its index (off -1),
// an image those at or below it (off -2), an entry's record adds one.
fn (mut h GroupHost) note_ckpts(batch []GrpBatch, ck []GrpCkpt, ckb []int) {
	if ck.len == 0 {
		return
	}
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	for k, c in ck {
		g := batch[ckb[k]].group
		if c.off == -1 {
			h.ckpts[g] = (h.ckpts[g] or { []GrpCkpt{} }).filter(it.index < c.index)
		} else if c.off == -2 {
			h.ckpts[g] = (h.ckpts[g] or { []GrpCkpt{} }).filter(it.index > c.index)
		} else {
			h.ckpts[g] << c
		}
	}
}

// ckpt_at — where a read back of `group` from `from` starts: the newest
// checkpoint at or below it, else the log's first record (under h.mu)
fn (h &GroupHost) ckpt_at(group string, from u64) i64 {
	l := h.ckpts[group] or { return i64(grp_log_magic.len) }
	mut lo := 0
	mut hi := l.len - 1
	mut off := i64(grp_log_magic.len)
	for lo <= hi {
		mid := (lo + hi) / 2
		if l[mid].index <= from {
			off = l[mid].off
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return off
}

// read_released reads back `group`'s released entries from..upto from the
// log, starting at offset `off`: the contiguous run from `from` on, at most
// about `max_bytes` of records read past the first it takes (under h.io).
fn (mut h GroupHost) read_released(group string, from u64, upto u64, off i64, runs []GrpTermRun, max_bytes int) ![]GrpEntry {
	mut out := []GrpEntry{}
	mut want := from
	mut taken := 0
	mut whole := []u8{}
	mut file := os.File{}
	mut is_file := false
	mut size := i64(0)
	if h.disk is GroupFileDisk && h.log_path != '' {
		file = os.open(h.log_path)!
		is_file = true
		size = i64(os.file_size(h.log_path))
	} else {
		whole = h.disk.read_all()!
		size = whole.len
	}
	defer {
		if is_file {
			file.close()
		}
	}
	mut at := off
	mut buf := []u8{}
	mut buf_at := i64(0) // the offset of buf[0]
	for at + 8 <= size && want <= upto {
		// the frame at `at`, read into buf when buf does not hold it whole
		if at < buf_at || at + 8 > buf_at + buf.len {
			buf, buf_at = h.read_chunk(mut file, is_file, whole, at, size, 8)!
		}
		mut hr := GrpReader{
			d:  buf
			at: int(at - buf_at)
		}
		n := int(hr.u32_())
		crc := hr.u32_()
		if n < 1 || at + 8 + n > size {
			break
		}
		if at + 8 + n > buf_at + buf.len {
			buf, buf_at = h.read_chunk(mut file, is_file, whole, at, size, 8 + n)!
			hr = GrpReader{
				d:  buf
				at: int(at - buf_at) + 8
			}
		}
		body := buf[hr.at..hr.at + n]
		at += 8 + n
		if cxstore.crc32_ieee(body) != crc {
			break
		}
		mut r := GrpReader{
			d:  body
			v2: true
		}
		if r.u8_() != u8(`E`) || r.bytes_().bytestr() != group {
			continue
		}
		e := r.entry_()
		if r.bad || e.index != want || e.term != grp_runs_term(runs, e.index) {
			continue
		}
		out << e
		want++
		taken += 8 + n
		if taken >= max_bytes {
			break
		}
	}
	return out
}

// read_chunk reads the log from `at`: at least `need` bytes, about
// grp_fetch_bytes when the log holds them
fn (mut h GroupHost) read_chunk(mut file os.File, is_file bool, whole []u8, at i64, size i64, need int) !([]u8, i64) {
	mut len := if need > grp_fetch_bytes { need } else { grp_fetch_bytes }
	if at + len > size {
		len = int(size - at)
	}
	if !is_file {
		return whole[int(at)..int(at) + len], at
	}
	mut b := []u8{len: len}
	got := file.read_bytes_into(u64(at), mut b)!
	return b[..got], at
}

// serve_fetches reads back the released entries each fetch of the batch asks
// for and hands them to the leader (send_fetched), whose next drain sends them
fn (mut h GroupHost) serve_fetches(batch []GrpBatch) {
	for b in batch {
		for f in b.ready.fetch {
			h.mu.@lock()
			mut n := h.groups[b.group] or {
				h.mu.unlock()
				continue
			}
			off := h.ckpt_at(b.group, f.from)
			runs := n.runs.clone()
			h.mu.unlock()
			ents := h.read_released(b.group, f.from, f.upto, off, runs, grp_fetch_bytes) or {
				[]GrpEntry{}
			}
			h.mu.@lock()
			n.send_fetched(f.to, ents)
			h.mu.unlock()
		}
	}
}

// release_applied lets each group of the batch go of the prefix it applied
// past its resident tail (a group with an image is compacted instead)
fn (mut h GroupHost) release_applied_groups(groups []string) {
	if h.snap_fn != unsafe { nil } {
		return
	}
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	for g in groups {
		mut n := h.groups[g] or { continue }
		n.release_tail(h.applied[g] or { 0 }, h.resident_entries, h.resident_bytes)
	}
}

// log_entries answers `group`'s log entries from..to (inclusive): the
// resident ones from memory, a released prefix read back from the log; an
// error when the log no longer holds one of them
pub fn (mut h GroupHost) log_entries(group string, from u64, to u64) ![]GrpEntry {
	h.io.@lock()
	defer {
		h.io.unlock()
	}
	h.mu.@lock()
	n := h.groups[group] or {
		h.mu.unlock()
		return error('no group ${group} on node ${h.id}')
	}
	mut disk_to := u64(0)
	mut runs := []GrpTermRun{}
	if n.released() && from <= n.snap_index {
		disk_to = if to < n.snap_index { to } else { n.snap_index }
		runs = n.runs.clone()
	}
	mut mem := []GrpEntry{}
	mut j := if disk_to > 0 { disk_to + 1 } else { from }
	for j <= to {
		e := n.entry(j) or {
			h.mu.unlock()
			return error('group ${group}: the log no longer holds entry ${j}')
		}
		mem << e
		j++
	}
	h.mu.unlock()
	mut out := []GrpEntry{cap: int(to - from + 1)}
	mut i := from
	for disk_to > 0 && i <= disk_to {
		h.mu.@lock()
		off := h.ckpt_at(group, i)
		h.mu.unlock()
		got := h.read_released(group, i, disk_to, off, runs, grp_fetch_bytes)!
		if got.len == 0 {
			return error('group ${group}: the log no longer holds entry ${i}')
		}
		out << got
		i += u64(got.len)
	}
	out << mem
	return out
}
