# digest_calamine.py FILE — the row count and a sha-256 over every sheet's name and rows as
# python-calamine reads them: two workbooks with the same digest read as the same values.
import sys, hashlib
from python_calamine import CalamineWorkbook

wb = CalamineWorkbook.from_path(sys.argv[1])
h, n = hashlib.sha256(), 0
for name in wb.sheet_names:
    h.update(repr(name).encode())
    for row in wb.get_sheet_by_name(name).to_python():
        h.update(repr(row).encode())
        n += 1
print(n, h.hexdigest())
