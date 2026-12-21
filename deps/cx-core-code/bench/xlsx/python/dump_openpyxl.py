# dump_openpyxl.py FILE — what openpyxl reads in an .xlsx, as canonical JSON for
# scripts/xlsx_crosscheck.cx: the epoch, the defined names, and per sheet its column widths,
# merged ranges and every cell that carries a value, a formula, a number format or a style
# other than the default. A cell's fields are strings in the spelling the cross-check renders
# cx's reading in: value as KIND:TEXT (int, float, str, bool, datetime, time, duration in
# seconds, error) or null; style keys with their default when unset (an absent horizontal
# alignment is general and an absent vertical one bottom, Excel's defaults).
import sys, json, datetime, openpyxl
from openpyxl.utils.datetime import CALENDAR_MAC_1904

DEFAULTS = {'formula': '', 'number-format': '', 'font-name': 'Calibri', 'font-size': '11',
            'bold': 'false', 'italic': 'false', 'strike': 'false', 'underline': 'none',
            'font-color': '', 'fill': '', 'align': 'general', 'valign': 'bottom', 'wrap': 'false',
            'border-top': 'none', 'border-bottom': 'none', 'border-left': 'none', 'border-right': 'none'}


def num(x):
    return str(int(x)) if float(x).is_integer() else repr(float(x))


def value(v, data_type):
    if v is None:
        return 'null'
    if isinstance(v, bool):
        return 'bool:' + ('true' if v else 'false')
    if isinstance(v, int):
        return f'int:{v}'
    if isinstance(v, float):
        return 'float:' + repr(v)
    if isinstance(v, datetime.datetime):
        return 'datetime:' + v.isoformat()
    if isinstance(v, datetime.date):
        return 'datetime:' + v.isoformat() + 'T00:00:00'
    if isinstance(v, datetime.time):
        return 'time:' + v.isoformat()
    if isinstance(v, datetime.timedelta):
        return 'duration:' + repr(v.total_seconds())
    return ('error:' if data_type == 'e' else 'str:') + str(v)


def rgb(color):
    if color is None or color.type != 'rgb' or not isinstance(color.rgb, str):
        return ''
    return color.rgb[-6:].upper()


def cell(c, f):
    d = {'value': value(c.value, c.data_type)}
    if f.data_type == 'f':
        d['formula'] = (f.value.text if hasattr(f.value, 'text') else str(f.value)).lstrip('=')
    if c.number_format != 'General':
        d['number-format'] = c.number_format
    font, fill, al, bd = c.font, c.fill, c.alignment, c.border
    d['font-name'] = font.name or 'Calibri'
    d['font-size'] = num(font.sz) if font.sz is not None else '11'
    d['bold'] = 'true' if font.b else 'false'
    d['italic'] = 'true' if font.i else 'false'
    d['strike'] = 'true' if font.strike else 'false'
    d['underline'] = font.u or 'none'
    d['font-color'] = rgb(font.color)
    d['fill'] = rgb(fill.fgColor) if fill.patternType == 'solid' else ''
    d['align'] = al.horizontal or 'general'
    d['valign'] = al.vertical or 'bottom'   # absent is Excel's default, bottom (spec §2.5)
    d['wrap'] = 'true' if al.wrap_text else 'false'
    for side in ('top', 'bottom', 'left', 'right'):
        d['border-' + side] = getattr(bd, side).style or 'none'
    return {k: v for k, v in d.items() if k == 'value' or DEFAULTS.get(k) != v}


def main(path):
    wf = openpyxl.load_workbook(path)                  # formulas as text
    wv = openpyxl.load_workbook(path, data_only=True)  # the cached values
    names = [{'name': n, 'refers-to': d.attr_text, 'sheet': ''} for n, d in wf.defined_names.items()]
    sheets = []
    for ws in wf:
        vs = wv[ws.title]
        names += [{'name': n, 'refers-to': d.attr_text, 'sheet': ws.title} for n, d in ws.defined_names.items()]
        cells = {}
        for row in ws.iter_rows():
            for f in row:
                c = vs[f.coordinate]
                d = cell(c, f)
                if len(d) > 1 or d['value'] != 'null':
                    cells[f.coordinate] = d
        widths = [{'min': d.min, 'max': d.max, 'width': repr(float(d.width))}
                  for d in ws.column_dimensions.values() if d.customWidth]
        sheets.append({'name': ws.title, 'cells': cells,
                       'columns': sorted(widths, key=lambda w: w['min']),
                       'merged': sorted(str(r) for r in ws.merged_cells.ranges)})
    print(json.dumps({'epoch': '1904' if wf.epoch == CALENDAR_MAC_1904 else '1900',
                      'defined-names': sorted(names, key=lambda n: (n['sheet'], n['name'])),
                      'sheets': sheets}, ensure_ascii=False, sort_keys=True))


main(sys.argv[1])
