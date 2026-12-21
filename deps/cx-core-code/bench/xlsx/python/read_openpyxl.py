# read_openpyxl.py FILE — every sheet with openpyxl read_only, values only, a row at a time;
# prints the row count. A competitor of cx `rows` (recorded).
import sys, openpyxl

wb = openpyxl.load_workbook(sys.argv[1], read_only=True)
print(sum(1 for ws in wb for _ in ws.iter_rows(values_only=True)))
