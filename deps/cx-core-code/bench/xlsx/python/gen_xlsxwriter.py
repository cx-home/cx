# gen_xlsxwriter.py OUT ROWS SHEETS [constant] — the bench workbook, and the write-side
# competitor: SHEETS sheets of a header row and ROWS rows, columns id (int), amount (float),
# label (10-char text), when (date, yyyy-mm-dd), ok (bool). `constant` is constant_memory.
import sys, datetime, xlsxwriter

out, rows, sheets = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
wb = xlsxwriter.Workbook(out, {'constant_memory': sys.argv[4:] == ['constant']})
dfmt = wb.add_format({'num_format': 'yyyy-mm-dd'})
base = datetime.datetime(2020, 1, 1)
for s in range(1, sheets + 1):
    ws = wb.add_worksheet(f'Sheet{s}')
    ws.write_row(0, 0, ['id', 'amount', 'label', 'when', 'ok'])
    for r in range(1, rows + 1):
        ws.write_number(r, 0, r)
        ws.write_number(r, 1, r * 1.25 + s)
        ws.write_string(r, 2, f'item-{r % 1000:05d}')
        ws.write_datetime(r, 3, base + datetime.timedelta(days=r % 3650), dfmt)
        ws.write_boolean(r, 4, r % 2 == 0)
wb.close()
