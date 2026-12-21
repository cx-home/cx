# write_pandas_ods.py OUT — the cross-check's ods written by pandas (engine='odf'): two sheets of
# typed cells (int, float, text, bool, date, datetime) and gaps.
import sys, datetime as dt, pandas as pd

a = pd.DataFrame({'sku': ['A-1', 'B-2', 'héllo 世界'], 'qty': [3, 4, 5], 'price': [1.5, -2.25, 1e21],
                  'ok': [True, False, True],
                  'when': [dt.datetime(2026, 10, 20), dt.datetime(2026, 10, 21, 9, 30), dt.datetime(1999, 12, 31, 23, 59, 59)]})
b = pd.DataFrame([['x', None, 1.5], [None, 'y', 2.0], ['  spaced  ', 'x&y<z>"w\'', None]])
with pd.ExcelWriter(sys.argv[1], engine='odf') as w:
    a.to_excel(w, sheet_name='Sales', index=False)
    b.to_excel(w, sheet_name='Gaps', index=False, header=False)
