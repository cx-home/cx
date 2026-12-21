module code

import arrow
import cx

// The columnar library is linked (-d cx_arrow_files, cx-columnar): the Parquet writer is arrow's.
fn parquet_write_columns(mut t arrow.TableColumns, path string) ! {
	arrow.write_parquet_columns(mut t, path)!
}

// parquet_read_back_text: a Parquet file read by the same library, as the table block's cx text
// (the round trip stdlib_parquet_write_test.v grades).
fn parquet_read_back_text(path string) !string {
	return cx.from_data_bin(arrow.read_parquet_to_data_bin(path)!)!
}
