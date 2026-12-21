/* The Computer Language Benchmarks Game
   https://salsa.debian.org/benchmarksgame-team/benchmarksgame/
 
   fair twin (pp2117-p1a): the counting tasks in parallel; otherwise
   Naive transliteration from bearophile's program 
   contributed by Isaac Gouy
*/

package main

import (
   "bufio"
   "fmt" 
   "os"
   "sort"
   "strings"
   "sync"
)

func seqLines() []string {
   in := bufio.NewScanner(os.Stdin)
   for in.Scan() {
      line := in.Text() 	 
      if strings.HasPrefix(line,">THREE") { break }     
   } 
   lines := []string{}
   for in.Scan() {
      line := in.Text() 	 
      if strings.HasPrefix(line,">") { break }    
      lines = append(lines,line)
   }   
   return lines
}

func baseCounts(bases int, seq string) map[string]int {
   counts := make(map[string]int)
   size := len(seq) + 1 - bases
   for i := 0; i < size; i++ {   
      nucleo := seq[i : i + bases]
      v, ok := counts[nucleo]
      if ok {
          counts[nucleo] = v+1      
      } else {
          counts[nucleo] = 1
      }
   }      
   return counts   
}

   type data struct {
      Key   string
      Count int
      Percent float64      
   }

func sortedFreq(bases int, seq string) []data {
   counts := []data{}
   for k, v := range baseCounts(bases, seq) {
      counts = append(counts, data{k,v,0.0})
   } 
   
   sort.Slice(counts, func(i,j int) bool {
         return counts[i].Count > counts[j].Count
   })
   
   size := len(seq) + 1 - bases   
   freqs := []data{}
   for _,e := range counts {    
      freqs = append(freqs, data{
            e.Key, 
            e.Count, 
            100.0 * float64(e.Count) / float64(size) })   
   }
   return freqs
}

func specificCount(code string, seq string) int {  
   return baseCounts(len(code),seq)[code]
}

func main() {
   lines := seqLines()
   var upper []string
   for _,s := range lines {   
      upper = append(upper,strings.ToUpper(s))   
   }
   seq := strings.Join(upper, "")

   // fair twin: the seven counting tasks run in parallel, one goroutine each (as the
   // cx port's [par] over its frames); output order unchanged
   codes := []string{"GGT", "GGTA", "GGTATT", "GGTATTTTAATT", "GGTATTTTAATTTATAGT"}
   freqs := make([][]data, 2)
   specs := make([]int, len(codes))
   var wg sync.WaitGroup
   for bi, base := range []int{1,2} {
      wg.Add(1)
      go func(bi, base int) { defer wg.Done(); freqs[bi] = sortedFreq(base,seq) }(bi, base)
   }
   for ci, code := range codes {
      wg.Add(1)
      go func(ci int, code string) { defer wg.Done(); specs[ci] = specificCount(code,seq) }(ci, code)
   }
   wg.Wait()
   for bi := range freqs {
      for _,e := range freqs[bi] {
         fmt.Printf("%s %.3f\n", e.Key, e.Percent)
      }
      fmt.Printf("\n")
   }
   for ci, code := range codes {
      fmt.Printf("%d\t%s\n", specs[ci], code)
   }
}

