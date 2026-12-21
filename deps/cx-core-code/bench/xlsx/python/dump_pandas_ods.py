# dump_pandas_ods.py FILE — what pandas (engine='odf') reads in an .ods, as canonical JSON for
# scripts/xlsx_crosscheck.cx: per sheet, every cell with a value, keyed by its A1 reference, the
# value as KIND:TEXT (num, str, bool, datetime, time). pandas types the values only, so numbers
# compare by value (num) and nothing else is read.
import sys, json, math, datetime as dt, pandas as pd
from openpyxl.utils import get_column_letter


def value(v):
    if hasattr(v, 'item') and not isinstance(v, (pd.Timestamp, dt.datetime)):
        v = v.item()
    if v is None or (isinstance(v, float) and math.isnan(v)) or v is pd.NaT:
        return 'null'
    if isinstance(v, bool):
        return 'bool:' + ('true' if v else 'false')
    if isinstance(v, (int, float)):
        return 'num:' + repr(float(v))
    if isinstance(v, (pd.Timestamp, dt.datetime)):
        return 'datetime:' + pd.Timestamp(v).to_pydatetime().isoformat()
    if isinstance(v, dt.date):
        return 'datetime:' + v.isoformat() + 'T00:00:00'
    if isinstance(v, dt.time):
        return 'time:' + v.isoformat()
    return 'str:' + str(v)


book = pd.read_excel(sys.argv[1], engine='odf', sheet_name=None, header=None)
sheets = []
for name, df in book.items():
    cells = {}
    for r, row in enumerate(df.itertuples(index=False), start=1):
        for c, v in enumerate(row, start=1):
            t = value(v)
            if t != 'null':
                cells[f'{get_column_letter(c)}{r}'] = {'value': t}
    sheets.append({'name': name, 'cells': cells})
print(json.dumps({'sheets': sheets}, ensure_ascii=False, sort_keys=True))
