// xlsxbench — the compiled reference of scripts/xlsx_bench.cx (recorded, not judged).
//
//	xlsxbench read FILE              every sheet, row by row; prints the row count
//	xlsxbench write OUT ROWS SHEETS  the bench workbook through the stream writer
package main

import (
	"fmt"
	"os"
	"strconv"
	"time"

	"github.com/xuri/excelize/v2"
)

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	switch os.Args[1] {
	case "read":
		f, err := excelize.OpenFile(os.Args[2])
		must(err)
		n := 0
		for _, name := range f.GetSheetList() {
			rows, err := f.Rows(name)
			must(err)
			for rows.Next() {
				_, err := rows.Columns()
				must(err)
				n++
			}
			must(rows.Close())
		}
		fmt.Println(n)
	case "write":
		rows, _ := strconv.Atoi(os.Args[3])
		sheets, _ := strconv.Atoi(os.Args[4])
		f := excelize.NewFile()
		base := time.Date(2020, 1, 1, 0, 0, 0, 0, time.UTC)
		code := "yyyy-mm-dd"
		dstyle, err := f.NewStyle(&excelize.Style{CustomNumFmt: &code})
		must(err)
		for s := 1; s <= sheets; s++ {
			name := fmt.Sprintf("Sheet%d", s)
			if s == 1 {
				must(f.SetSheetName("Sheet1", name))
			} else {
				_, err := f.NewSheet(name)
				must(err)
			}
			sw, err := f.NewStreamWriter(name)
			must(err)
			must(sw.SetRow("A1", []interface{}{"id", "amount", "label", "when", "ok"}))
			for r := 1; r <= rows; r++ {
				cell, _ := excelize.CoordinatesToCellName(1, r+1)
				must(sw.SetRow(cell, []interface{}{r, float64(r)*1.25 + float64(s),
					fmt.Sprintf("item-%05d", r%1000),
					excelize.Cell{StyleID: dstyle, Value: base.AddDate(0, 0, r%3650)}, r%2 == 0}))
			}
			must(sw.Flush())
		}
		must(f.SaveAs(os.Args[2]))
	}
}
