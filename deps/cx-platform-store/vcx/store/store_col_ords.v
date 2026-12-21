module store

// ColOrds: a column-cache table's rows' document places (ColFill.ords; cx-platform-store#171
// C1). A visit gives rows their places in visit order, so a loaded table's places are runs that
// go up by one: run k holds the rows from rows[k] up to the next run's first row (or `n`), row
// i's place is firsts[k] + (i - rows[k]). A sequential load is one run. A document with several
// rows of the table repeats its place and another table's document skips one: each starts a
// run. When the runs exceed col_ords_runs_free and n / col_ords_dense_div, the table keeps the
// dense array (`dense`) instead, so a table of scattered places costs what it did before.
struct ColOrds {
mut:
	n      int
	rows   []u32
	firsts []u32
	dense  []u32
	is_d   bool
}

// runs any table may keep; above it a table keeps runs only while they are at most
// 1/col_ords_dense_div of its rows
const col_ords_runs_free = 256
const col_ords_dense_div = 64

fn (o &ColOrds) len() int {
	return o.n
}

// run_of: the run that holds row i (runs form)
fn (o &ColOrds) run_of(i int) int {
	mut lo := 0
	mut hi := o.rows.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if int(o.rows[mid]) <= i {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// run_end: the row after run k's last
fn (o &ColOrds) run_end(k int) int {
	return if k + 1 < o.rows.len { int(o.rows[k + 1]) } else { o.n }
}

// at: row i's place
fn (o &ColOrds) at(i int) u32 {
	if o.is_d {
		return o.dense[i]
	}
	k := o.run_of(i)
	return o.firsts[k] + u32(i - int(o.rows[k]))
}

// push appends a row at the place x
fn (mut o ColOrds) push(x u32) {
	if o.is_d {
		o.dense << x
		o.n++
		return
	}
	if o.n > 0 {
		k := o.rows.len - 1
		if u64(o.firsts[k]) + u64(o.n - int(o.rows[k])) == u64(x) {
			o.n++
			return
		}
	}
	o.rows << u32(o.n)
	o.firsts << x
	o.n++
	o.settle()
}

// settle: the dense array once the runs are too many for the rows
fn (mut o ColOrds) settle() {
	if o.is_d || o.rows.len <= col_ords_runs_free || o.rows.len * col_ords_dense_div <= o.n {
		return
	}
	mut d := []u32{len: o.n}
	for k in 0 .. o.rows.len {
		end := o.run_end(k)
		for i in int(o.rows[k]) .. end {
			d[i] = o.firsts[k] + u32(i - int(o.rows[k]))
		}
	}
	o.dense = d
	o.rows = []u32{}
	o.firsts = []u32{}
	o.is_d = true
}

// delete takes row p out (the rows after it move up one)
fn (mut o ColOrds) delete(p int) {
	if o.is_d {
		o.dense.delete(p)
		o.n--
		return
	}
	k := o.run_of(p)
	start := int(o.rows[k])
	end := o.run_end(k)
	mut next := k + 1 // the first run whose first row moves up one
	if end - start == 1 {
		// the run was row p alone
		o.rows.delete(k)
		o.firsts.delete(k)
		next = k
	} else if p == start {
		o.firsts[k]++
	} else if p + 1 < end {
		// the rows after p in the run go on from p's place + 1, now from row p
		o.rows.insert(k + 1, u32(p + 1))
		o.firsts.insert(k + 1, o.firsts[k] + u32(p + 1 - start))
	}
	for j in next .. o.rows.len {
		o.rows[j]--
	}
	o.n--
	// two runs that now meet as one
	if next > 0 && next < o.rows.len {
		a := next - 1
		if u64(o.firsts[a]) + u64(int(o.rows[next]) - int(o.rows[a])) == u64(o.firsts[next]) {
			o.rows.delete(next)
			o.firsts.delete(next)
		}
	}
	o.settle()
}

// first_row: the first row at the place x (-1: none)
fn (o &ColOrds) first_row(x u32) int {
	if o.is_d {
		return o.dense.index(x)
	}
	for k in 0 .. o.rows.len {
		f := o.firsts[k]
		if x >= f && u64(x) < u64(f) + u64(o.run_end(k) - int(o.rows[k])) {
			return int(o.rows[k]) + int(x - f)
		}
	}
	return -1
}

// rows_of: the rows at the place x, in row order
fn (o &ColOrds) rows_of(x u32) []int {
	mut rs := []int{}
	if o.is_d {
		for i, v in o.dense {
			if v == x {
				rs << i
			}
		}
		return rs
	}
	for k in 0 .. o.rows.len {
		f := o.firsts[k]
		if x >= f && u64(x) < u64(f) + u64(o.run_end(k) - int(o.rows[k])) {
			rs << int(o.rows[k]) + int(x - f)
		}
	}
	return rs
}

// bytes: what the places hold
fn (o &ColOrds) bytes() i64 {
	return i64(o.dense.cap + o.rows.cap + o.firsts.cap) * 4
}
