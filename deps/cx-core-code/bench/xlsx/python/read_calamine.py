# read_calamine.py FILE — the whole workbook to Python values, every sheet's rows held at once
# (the work cx `parse` does); prints the row count. The competitor of cx `parse`.
import sys
from python_calamine import CalamineWorkbook

wb = CalamineWorkbook.from_path(sys.argv[1])
sheets = [wb.get_sheet_by_name(name).to_python() for name in wb.sheet_names]
print(sum(len(rows) for rows in sheets))
