#!/bin/sh
# cc_kit.sh — the C compiler V runs for `make cli-kit` (cx-private#1934 s2b).
# It runs the real compiler with V's arguments unchanged (so the kit's cx is
# the same build as `make cli`), then records that build as a link kit in
# $CX_KIT_DIR: the C sources compiled with -c into libcx-cli.a, and the link
# inputs (archives, objects, -l/-L/-framework/-Wl flags) in link.args, one per
# line. `cx build --native` links the program's generated functions with the
# kit; no V and no cx source is needed there.
set -eu
: "${CX_KIT_DIR:?}"
REAL=${CX_KIT_CC:-cc}
# expand V's @response-file arguments into one argument per line
args=$CX_KIT_DIR/args.txt; : > "$args"
for a in "$@"; do
  case "$a" in
    @*) xargs -n1 < "${a#@}" >> "$args" ;;
    *) printf '%s\n' "$a" >> "$args" ;;
  esac
done
"$REAL" "$@"
# only the final link of the executable makes the kit (V may call cc for
# probes or thirdparty objects first: those have -c or no -o)
grep -qx -- '-c' "$args" && exit 0
grep -qx -- '-o' "$args" || exit 0
obj=$CX_KIT_DIR/obj; rm -rf "$obj"; mkdir -p "$obj"
cflags=$CX_KIT_DIR/cflags.txt; : > "$cflags"; : > "$CX_KIT_DIR/link.args"; : > "$CX_KIT_DIR/sources.txt"
skip=0; prev=''
while IFS= read -r a; do
  if [ $skip = 1 ]; then skip=0; [ "$prev" = -framework ] && printf '%s\n%s\n' -framework "$a" >> "$CX_KIT_DIR/link.args"; [ "$prev" = -x ] && printf '%s\n%s\n' -x "$a" >> "$cflags"; prev=''; continue; fi
  case "$a" in
    -o) skip=1; prev=-o ;;
    -framework) skip=1; prev=-framework ;;
    -x) skip=1; prev=-x ;;
    *.c|*.m) printf '%s\n' "$a" >> "$CX_KIT_DIR/sources.txt" ;;
    *.o|*.a|*.dylib|*.so) printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args" ;;
    -l*|-L*|-Wl,*|-rdynamic|-pthread|-lpthread) printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args"; case "$a" in -pthread) printf '%s\n' "$a" >> "$cflags";; esac ;;
    *) printf '%s\n' "$a" >> "$cflags" ;;
  esac
done < "$args"
# the kit owns its link inputs: every object/archive is copied in (V's are in
# its module cache, which is machine-local and may be pruned), and a -l name
# found as lib<name>.a in a -L directory becomes that archive's copy; system
# libraries (-lm, -lc++, -framework ...) stay as flags; a dynamic-only -l keeps
# the -L directory it was found in (cx-platform-reference#15)
lk=$CX_KIT_DIR/link; rm -rf "$lk"; mkdir -p "$lk"
raw=$CX_KIT_DIR/link.raw; mv "$CX_KIT_DIR/link.args" "$raw"; : > "$CX_KIT_DIR/link.args"
ldirs=$(grep '^-L' "$raw" | sed 's/^-L//' || true)
n=0; fw=0
while IFS= read -r a; do
  if [ $fw = 1 ]; then fw=0; printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args"; continue; fi
  case "$a" in
    -framework) fw=1; printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args" ;;
    -L*) ;;
    -l*)
      f=''
      for d in $ldirs; do [ -f "$d/lib${a#-l}.a" ] && { f="$d/lib${a#-l}.a"; break; }; done
      if [ -n "$f" ]; then n=$((n+1)); cp "$f" "$lk/$n-$(basename "$f")"; printf '%s\n' "$lk/$n-$(basename "$f")" >> "$CX_KIT_DIR/link.args"
      else
        # a dynamic-only library (libpq, libmysqlclient, libssl in a columnar
        # kit: cx-platform-reference#15) keeps the -L directory it is found in,
        # once, ahead of its -l: the kit links it from there as the build did
        # (the library is the system's or the profile's, not copied in)
        for d in $ldirs; do
          for x in dylib so tbd; do
            if [ -f "$d/lib${a#-l}.$x" ]; then
              grep -qxF -- "-L$d" "$CX_KIT_DIR/link.args" || printf '%s\n' "-L$d" >> "$CX_KIT_DIR/link.args"
              break 2
            fi
          done
        done
        printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args"
      fi ;;
    -*) printf '%s\n' "$a" >> "$CX_KIT_DIR/link.args" ;;
    *) n=$((n+1)); cp "$a" "$lk/$n-$(basename "$a")"; printf '%s\n' "$lk/$n-$(basename "$a")" >> "$CX_KIT_DIR/link.args" ;;
  esac
done < "$raw"
i=0
while IFS= read -r src; do
  i=$((i+1))
  xargs "$REAL" -c -o "$obj/$i.o" "$src" < "$cflags"
done < "$CX_KIT_DIR/sources.txt"
rm -f "$CX_KIT_DIR/libcx-cli.a"
ar rcs "$CX_KIT_DIR/libcx-cli.a" "$obj"/*.o
printf '%s\n' "$REAL" > "$CX_KIT_DIR/cc.txt"
