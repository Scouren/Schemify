#!/bin/sh
# Builds ngspice from its official source for this computer: the batch simulator with XSPICE code
# models, CIDER and OSDI (Verilog-A) models, no window and no X11. Run by Schemify in the
# unpacked source with PREFIX (where to install), FINAL (where PREFIX is moved afterwards: ngspice
# keeps the paths of its startup file and code models) and JOBS; nothing else is written. What it
# prints is shown while it runs. Any POSIX sh, with gcc or clang as `cc`: Linux, and macOS with
# Apple's command line tools.
set -eu
case $FINAL in *[[:space:]]*)
  echo "ngspice cannot be built into a folder with a space in its path: $FINAL"
  exit 1 ;;
esac
CC=${CC:-cc}
export CC
# Whether `cc` takes the options and links this program.
takes() { printf '%s\n' "$1" >try.c; shift; "$CC" "$@" try.c -o try.out >/dev/null 2>&1; }
flags=-O2
for cpu in -march=native -mcpu=native; do
  if takes 'int main(void) { return 0; }' -O2 "$cpu"; then flags="-O2 $cpu"; break; fi
done
omp=--disable-openmp # Apple's clang brings no OpenMP: then it runs on one core
if takes '#include <omp.h>
int main(void) { return omp_get_max_threads() < 1; }' -fopenmp; then omp=--enable-openmp; fi
rm -f try.c try.out
echo "== configure ($CC $flags $omp)"
./configure --prefix="$FINAL" --without-x --with-readline=no --disable-debug \
  --enable-xspice --enable-cider --enable-osdi "$omp" CFLAGS="$flags"
echo "== make ($JOBS at a time)"
make -j"$JOBS"
echo "== make install"
make install DESTDIR="$PREFIX/.stage"
mv "$PREFIX/.stage$FINAL"/* "$PREFIX"
rm -rf "$PREFIX/.stage"
