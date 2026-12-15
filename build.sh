#!/bin/bash
# Usage: build.sh <intel|nvhpc> [<label> [<MOM6 source dir>]]
# Builds driver/kappa_shear_driver.F90 with the MOM6 source in <MOM6 source dir> (default: the
# src/MOM6 that this directory belongs to) into build-<toolchain>-<label>/kappa_shear_driver.
# The flags are those of the benchmark_ALE-kappa builds: ifx -O3 for cascadelake, and nvfortran -O4 with
# OpenMP offload (-mp=gpu -stdpar=gpu) for the GPUs.  Only the modules that the driver uses, directly or
# through other modules (about 150 of the 320 source files), are compiled.  Running this script again after
# editing the source only recompiles the files that changed and what depends on them.
# The driver source is not in the MOM6 tree, so the same driver builds with any worktree whose public
# kappa_shear interfaces it matches.
set -euo pipefail
MARCH=${MARCH:-cascadelake}   # The ifx -march and -mtune target, for example sapphirerapids on the normalsr queue.
TC=${1:?"usage: build.sh <intel|nvhpc> [<label> [<MOM6 source dir>]]"}
LABEL=${2:-main}
D=$(dirname "$(readlink -f "$0")")
SRC=$(readlink -f "${3:-$D/../../src/MOM6}")
FMS=$(readlink -f "$D/../../shared/fms")
B=$D/build-$TC-$LABEL

case $TC in
  intel)
    module load intel-compiler-llvm/2025.3.2 openmpi/5.0.8 netcdf/4.9.2 python3-as-python 2>/dev/null
    CONF=(FC=ifx CC=icx "CFLAGS=-g -O2" PYTHON=python
          "FCFLAGS=-g -O3 -march=$MARCH -mtune=$MARCH -qno-opt-dynamic-align -fp-model source -I$FMS/build"
          "LDFLAGS=-L$FMS/build -O3 -march=$MARCH -mtune=$MARCH") ;;
  nvhpc)
    module load nvidia-hpc-sdk/26.9 openmpi/5.0.8 cuda/12.9.0 netcdf/4.9.2 python3-as-python 2>/dev/null
    CONF=(FC=nvfortran CC=nvc "CFLAGS=-g -O2" PYTHON=python
          "FCFLAGS=-O4 -Mnovect -Mnofma -acc=gpu -mp=gpu -gpu=mem:separate,cc70,cc80,cc90 -Minline=flux_elem,flux_elem_OBC,ratio_max -Minfo=accel,mp -stdpar=gpu -I$FMS/build-nvhpc"
          "LDFLAGS=-cudalib=nvtx -mp=gpu -gpu=cc70,cc80,cc90 -L$FMS/build-nvhpc") ;;
  *) echo "toolchain must be intel or nvhpc" >&2 ; exit 2 ;;
esac

# The configure script finds the driver relative to <source>/config_src/drivers.
DRV=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$D/driver" "$SRC/config_src/drivers")

mkdir -p "$B" ; cd "$B"
if [ ! -f Makefile ]; then
  # Generate the configure script from a copy of the source's ac/ directory, to leave the source tree alone.
  rm -rf ac-copy ; cp -a "$SRC/ac" ac-copy
  ( cd ac-copy && aclocal && autoconf -o "$B/configure" ) > autoconf.log 2>&1 || { tail -30 autoconf.log ; exit 1 ; }
  ./configure --config-cache --srcdir="$SRC" --with-driver="$DRV" "${CONF[@]}" > configure.log 2>&1 \
    || { tail -30 configure.log ; exit 1 ; }
fi
make -j "${PBS_NCPUS:-8}" kappa_shear_driver 2>&1 | tee -a make.log | grep -v "^ *$" | tail -${TAIL:-5}
ls -la "$B/kappa_shear_driver"
