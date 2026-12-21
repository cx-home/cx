module code

import arrow

// The columnar library is not linked in this cx (built without -d cx_arrow_files): parquet:write
// says so — the cx that carries it is cx-columnar (`make columnar-cx`, cx-private#2025).
fn parquet_write_columns(mut t arrow.TableColumns, path string) ! {
	return error('E_NO_CALLABLE: parquet:write needs the columnar library — this cx is built without it; cx-columnar (make columnar-cx) carries the Parquet writer')
}
