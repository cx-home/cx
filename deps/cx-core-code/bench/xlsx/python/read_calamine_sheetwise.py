# read_calamine_sheetwise.py FILE — every sheet to Python values one at a time, each sheet's rows
# dropped before the next is read; prints the row count. A competitor of cx `rows`.
import sys
from python_calamine import CalamineWorkbook

wb = CalamineWorkbook.from_path(sys.argv[1])
n = 0
for name in wb.sheet_names:
    n += len(wb.get_sheet_by_name(name).to_python())
print(n)
