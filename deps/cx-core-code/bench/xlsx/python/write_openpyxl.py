# write_openpyxl.py OUT OUT1904 — the cross-check's feature workbooks written by openpyxl: typed
# cells of every kind (int, float, text, bool, error, date, datetime, time, duration), formulas,
# number formats, every style key, column widths, merged ranges, defined names (global and
# sheet-local), two sheets; and OUT1904 under the 1904 epoch.
import sys, datetime as dt, openpyxl
from openpyxl.styles import Font, PatternFill, Alignment, Border, Side
from openpyxl.workbook.defined_name import DefinedName
from openpyxl.utils.datetime import CALENDAR_MAC_1904

wb = openpyxl.Workbook()
ws = wb.active
ws.title = 'Sales'
ws.append(['sku', 'qty', 'when', 'at', 'clock', 'span', 'ok', 'gap', 'neg', 'big', 'frac'])
ws.append(['A-1', 3, dt.date(2026, 10, 20), dt.datetime(2026, 10, 21, 9, 30), dt.time(9, 30),
           dt.timedelta(hours=1, minutes=30), True, None, -2.5, 1e21, 0.1])
ws.append(['x&y<z>"w\'', '  spaced  ', 'tab\there', 'line\nbreak', '=B2*2', '=A1&"!"', '=B2>1',
           '=SUM(B2:B3)', '#DIV/0!', dt.datetime(2026, 10, 20, 12, 0, 0, 500000), 'héllo 世界'])
ws['A4'] = 1.5
ws['A4'].number_format = '0.00'
ws['B4'] = 'styled'
ws['B4'].font = Font(name='Arial', size=12, bold=True, italic=True, underline='single', color='FF0000')
ws['B4'].fill = PatternFill('solid', fgColor='FFFF00')
ws['B4'].alignment = Alignment(horizontal='center', vertical='top', wrap_text=True)
thin = Side(style='thin')
ws['B4'].border = Border(top=thin, bottom=thin, left=thin, right=thin)
ws['C4'] = 1
ws['C4'].border = Border(top=thin, bottom=Side(style='double'), left=Side(style='medium'), right=Side(style='thick'))
ws['D4'] = dt.date(2026, 10, 20)
ws['D4'].number_format = 'd-mmm-yy'
ws['E4'] = 0.25
ws['E4'].number_format = '0.0%'
ws['F4'].fill = PatternFill('solid', fgColor='00FF00')
ws['G4'] = 's'
ws['G4'].font = Font(size=10.5, strike=True, underline='double')
ws['G4'].alignment = Alignment(horizontal='right', vertical='center')
for ref, style, align in (('H4', 'dashed', 'justify'), ('I4', 'dotted', 'left'), ('J4', 'hair', 'general'),
                          ('K4', 'medium', None)):
    ws[ref] = ref
    s = Side(style=style)
    ws[ref].border = Border(top=s, bottom=s, left=s, right=s)
    if align:
        ws[ref].alignment = Alignment(horizontal=align)
ws.append([])
ws.append(['after empty', 1e-7, 2026])
ws.column_dimensions['A'].width = 14.0
ws.column_dimensions.group('B', 'C', hidden=False)
ws.column_dimensions['B'].width = 8.5
ws.merge_cells('A7:C7')
ws.merge_cells('D7:E8')
wb.defined_names['Total'] = DefinedName('Total', attr_text='Sales!$B$2:$B$3')
ws.defined_names['Local'] = DefinedName('Local', attr_text='Sales!$A$1')
w2 = wb.create_sheet('Ünïcode 表')
w2.append(['héllo 世界', 42, False])
wb.save(sys.argv[1])

w4 = openpyxl.Workbook()
w4.epoch = CALENDAR_MAC_1904
t = w4.active
t.title = 'T'
t.append([dt.date(1904, 1, 2), dt.datetime(2026, 10, 20, 12, 0), dt.time(12, 0), dt.date(2026, 10, 20)])
w4.save(sys.argv[2])
