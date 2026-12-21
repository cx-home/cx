(: bench/name_index/basex_create.xq — the reference corpus of name_index_bench.cx as $n documents of one BaseX
   database `c` (default options: the path and attribute indexes BaseX builds by default). :)
declare variable $n external;
declare function local:rec($k as xs:integer) as element(rec) {
  if ($k mod 1000 = 0) then
    <rec id='{$k}'><name>r{$k}</name><kind>k3</kind><flag v='on'/><alert level='2'/></rec>
  else if ($k mod 100 = 0) then
    <rec id='{$k}'><name>r{$k}</name><kind>k{$k mod 3}</kind><flag v='{if ($k mod 200 = 0) then 'on' else 'off'}'/></rec>
  else
    <rec id='{$k}'><name>r{$k}</name><kind>k{$k mod 3}</kind></rec>
};
db:create('c',
  for $k in 1 to xs:integer($n) return document { local:rec($k) },
  for $k in 1 to xs:integer($n) return 'r' || $k || '.xml')
