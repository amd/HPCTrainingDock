#!/bin/bash
#
# leaf_modulefile_helpers.sh -- shared functions for the install-only leaf
# scripts (run_rocm_afar_install.sh, run_rocm_therock_afar_install.sh,
# run_rocm_therock_install.sh).
#
# Source-only (no top-level side effects); each leaf script calls the
# functions defined here after writing its parent rocm/<v> modulefile.
#
# ----------------------------------------------------------------------------
# emit_per_package_modulefiles -- write amdclang / hipfort / opencl modulefiles
# under ${mod_subdir}/{amdclang,hipfort,opencl}/<ver>.lua, mirroring the shape
# of the modulefiles emitted by the in-container rocm/scripts/rocm_setup.sh
# (and packaged via bare_system/deploy_module_package.sh) for regular numeric
# SDK builds.  The reference layout is:
#
#   ${TOP_MODULE_PATH}/rocm-<v>/amdclang/<AMDCLANG_VER>-<v>.lua
#   ${TOP_MODULE_PATH}/rocm-<v>/hipfort/<v>.lua
#   ${TOP_MODULE_PATH}/rocm-<v>/opencl/<v>.lua
#
# For AFAR / TheRock-AFAR / TheRock-proper installs the install-only leaf
# scripts skip the in-container Makefile path entirely, so this helper exists
# to close that gap.
#
# Each emission is feature-gated on the actual presence of the relevant SDK
# component in ${install_dir}, because AFAR and TheRock-AFAR drops don't
# always carry opencl/ or hipfort .mod files -- writing a modulefile that points
# at non-existent paths would just confuse users.
#
# Args (positional):
#   $1 mod_subdir     destination dir, e.g. ${TOP_MODULE_PATH}/rocm-afar-22.1.0
#                     (matches the rocm-* MODULEPATH prepend in the parent
#                     rocm/<v> modulefile so the secondary modules are
#                     visible once the parent is loaded)
#   $2 version_label  the version suffix used in filenames + whatis(Version),
#                     typically ${ROCM_NUMERIC}
#   $3 parent_module  e.g. rocm/afar-22.1.0-7.1.0 -- used as prereq() in the
#                     amdclang modulefile so lmod refuses to load it on its
#                     own
#   $4 install_dir    SDK install root, e.g. /nfsapps/opt/rocm-afar-22.1.0
#   $5 leaf_name      basename of the caller (for whatis Built-by)
#   $6 leaf_commit    short git sha of the caller (12 chars or "unknown")
#   $7 leaf_dirty     "clean" / "dirty" / "unknown"
#
# Writes (sudo, root:root, 0644):
#   ${mod_subdir}/amdclang/<AMDCLANG_VER>-<version_label>.lua  (if amdclang present)
#   ${mod_subdir}/hipfort/<version_label>.lua                  (if hipfort/amdgcn/hipfort.mod present)
#   ${mod_subdir}/opencl/<version_label>.lua                   (if opencl/bin present)
#
# Prints a one-line per-package status (`+ <path>` for emit, `- <pkg> skipped`
# for the gated-off case) so each leaf script's stdout shows exactly what
# landed.
# ----------------------------------------------------------------------------
emit_per_package_modulefiles() {
   local _mod_subdir="$1"
   local _version_label="$2"
   local _parent_module="$3"
   local _install_dir="$4"
   local _leaf_name="$5"
   local _leaf_commit="$6"
   local _leaf_dirty="$7"

   if [[ -z "${_mod_subdir}"    || -z "${_version_label}" || \
         -z "${_parent_module}" || -z "${_install_dir}"   || \
         -z "${_leaf_name}"     || -z "${_leaf_commit}"   || \
         -z "${_leaf_dirty}" ]]; then
      echo "ERROR: emit_per_package_modulefiles: all 7 args are required" >&2
      return 2
   fi

   # Honor the caller's sudo / Cray decisions (sourced into the same shell, so
   # these globals are visible). Defaults keep the original root-owned .lua
   # behavior for callers that don't set them.
   local _sudo="${SUDO-sudo}"
   # Flavor comes from TCL_MODULE; CRAY_SYSTEM is the fallback so callers
   # predating the Tcl-vs-Cray split behave exactly as before.
   local _tcl="${TCL_MODULE:-${CRAY_SYSTEM:-0}}"
   local _ext=".lua"; [ "${_tcl}" = "1" ] && _ext=""
   # chown to root only when running with sudo; no-op otherwise.
   _chown_root() { [ -z "${_sudo}" ] && return 0; ${_sudo} chown "$@"; }

   echo "[per-package modulefiles] target dir: ${_mod_subdir}"
   echo "[per-package modulefiles] parent module: ${_parent_module}"
   echo "[per-package modulefiles] version label: ${_version_label}  (tcl=${_tcl}, sudo='${_sudo}')"

   # ---------------- amdclang ----------------------------------------------
   # Unified regex: matches "AMD clang version 22.0.0git ..." (numeric +
   # AFAR-proper trees) AND "AMD AFAR drop #23.X.Y ... clang version
   # 23.0.0git ..." (TheRock-AFAR trees) -- both produce the actual AMD
   # clang major.minor.patch.
   if [[ -x "${_install_dir}/llvm/bin/amdclang" ]]; then
      local _amdclang_ver
      _amdclang_ver=$("${_install_dir}/llvm/bin/amdclang" --version 2>/dev/null | head -1 \
                       | grep -oE 'clang version [^ ]+' \
                       | awk '{print $3}' | tr -d -c '[:digit:]\.')
      [[ -z "${_amdclang_ver}" ]] && _amdclang_ver="unknown"
      # Cray Tcl uses a clean version-only basename (matches the in-container
      # rocm_setup.sh Cray branch); Lmod keeps the <clangver>-<label> form.
      local _amdclang_file
      if [ "${_tcl}" = "1" ]; then
         _amdclang_file="${_mod_subdir}/amdclang/${_version_label}"
      else
         _amdclang_file="${_mod_subdir}/amdclang/${_amdclang_ver}-${_version_label}.lua"
      fi
      ${_sudo} mkdir -p "${_mod_subdir}/amdclang"
      if [ "${_tcl}" = "1" ]; then
      ${_sudo} tee "${_amdclang_file}" >/dev/null <<EOF
#%Module
# AMDCLANG ${_version_label}  -- Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})
conflict amdclang
module-whatis "AMDCLANG ${_version_label} (AMD LLVM compiler drivers)"
prereq ${_parent_module}
set base      ${_install_dir}/llvm
set rocm_base ${_install_dir}
setenv CC          \$base/bin/amdclang
setenv CXX         \$base/bin/amdclang++
setenv FC          \$base/bin/amdflang
setenv OMPI_CC     \$base/bin/amdclang
setenv OMPI_CXX    \$base/bin/amdclang++
setenv OMPI_FC     \$base/bin/amdflang
setenv F77         \$base/bin/amdflang
setenv F90         \$base/bin/amdflang
setenv STDPAR_PATH \$rocm_base/include/thrust/system/hip/hipstdpar
setenv STDPAR_CXX  \$base/bin/amdclang++
prepend-path PATH            \$base/bin
prepend-path LD_LIBRARY_PATH \$base/lib
prepend-path LD_RUN_PATH     \$base/lib
prepend-path CPATH           \$base/include
EOF
      else
      ${_sudo} tee "${_amdclang_file}" >/dev/null <<EOF
whatis("Name: AMDCLANG")
whatis("Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})")
whatis("Version: ${_version_label}")
whatis("Category: AMD")
whatis("AMDCLANG")

local base      = "${_install_dir}/llvm"
local rocm_base = "${_install_dir}"

setenv("CC",       pathJoin(base, "bin/amdclang"))
setenv("CXX",      pathJoin(base, "bin/amdclang++"))
setenv("FC",       pathJoin(base, "bin/amdflang"))
setenv("OMPI_CC",  pathJoin(base, "bin/amdclang"))
setenv("OMPI_CXX", pathJoin(base, "bin/amdclang++"))
setenv("OMPI_FC",  pathJoin(base, "bin/amdflang"))
setenv("F77",      pathJoin(base, "bin/amdflang"))
setenv("F90",      pathJoin(base, "bin/amdflang"))
setenv("STDPAR_PATH", pathJoin(rocm_base, "include/thrust/system/hip/hipstdpar"))
setenv("STDPAR_CXX",  pathJoin(base, "bin/amdclang++"))
prepend_path("PATH",            pathJoin(base, "bin"))
prepend_path("LD_LIBRARY_PATH", pathJoin(base, "lib"))
prepend_path("LD_RUN_PATH",     pathJoin(base, "lib"))
prepend_path("CPATH",           pathJoin(base, "include"))
prereq("${_parent_module}")
family("compiler")
EOF
      fi
      _chown_root root:root "${_amdclang_file}"
      ${_sudo} chmod 644 "${_amdclang_file}"
      echo "  + ${_amdclang_file}"
   else
      echo "  - amdclang skipped (no ${_install_dir}/llvm/bin/amdclang)"
   fi

   # ---------------- hipfort ----------------------------------------------
   # The hipfort .mod / libhipfort-amdgcn.a location differs per SDK flavor:
   #   numeric ROCm   include/hipfort/amdgcn                    lib
   #   AFAR <= 23.x   llvm/include/hipfort/amdgcn               llvm/lib
   #   AFAR >= 24.x   llvm/include/fortran/flang/hipfort/amdgcn llvm/lib/fortran/flang
   # Fortran compilers ignore CPATH, so the .mod dir is also exported as an -I
   # in HIPFORT_FFLAGS and appended to FFLAGS/FCFLAGS.
   local _hipfort_inc_rel="" _hipfort_lib_rel="" _rel
   for _rel in include/hipfort llvm/include/hipfort llvm/include/fortran/flang/hipfort; do
      if [[ -f "${_install_dir}/${_rel}/amdgcn/hipfort.mod" ]]; then
         _hipfort_inc_rel="${_rel}"; break
      fi
   done
   for _rel in lib llvm/lib llvm/lib/fortran/flang; do
      if [[ -f "${_install_dir}/${_rel}/libhipfort-amdgcn.a" ]]; then
         _hipfort_lib_rel="${_rel}"; break
      fi
   done
   if [[ -n "${_hipfort_inc_rel}" ]]; then
      if [[ -z "${_hipfort_lib_rel}" ]]; then
         echo "  WARNING: hipfort .mod found but no libhipfort-amdgcn.a; HIPFORT_LIB falls back to lib" >&2
         _hipfort_lib_rel="lib"
      fi
      local _hipfort_file="${_mod_subdir}/hipfort/${_version_label}${_ext}"
      ${_sudo} mkdir -p "${_mod_subdir}/hipfort"
      if [ "${_tcl}" = "1" ]; then
      ${_sudo} tee "${_hipfort_file}" >/dev/null <<EOF
#%Module
# ROCm HIPFort ${_version_label}  -- Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})
module-whatis "ROCm HIPFort ${_version_label}"
module load amdclang/${_version_label}
set base ${_install_dir}
append-path  LD_LIBRARY_PATH \$base/lib
setenv LIBS        "-L\$base/${_hipfort_lib_rel} -lhipfort-amdgcn"
setenv HIPFORT_LIB \$base/${_hipfort_lib_rel}
setenv HIPFORT_INC \$base/${_hipfort_inc_rel}
setenv HIPFORT_FFLAGS "-I\$base/${_hipfort_inc_rel}/amdgcn"
append-path -d " " FFLAGS  "-I\$base/${_hipfort_inc_rel}/amdgcn"
append-path -d " " FCFLAGS "-I\$base/${_hipfort_inc_rel}/amdgcn"
EOF
      else
      ${_sudo} tee "${_hipfort_file}" >/dev/null <<EOF
whatis("Name: ROCm HIPFort")
whatis("Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})")
whatis("Version: ${_version_label}")
help([[
Compile: \$FC \$HIPFORT_FFLAGS -c prog.f90   (also appended to \$FFLAGS / \$FCFLAGS)
Link:    \$FC prog.o \$LIBS -L\$ROCM_PATH/lib -lamdhip64
]])
load("amdclang")
local base = "${_install_dir}"
local hipfort_mod = pathJoin(base, "${_hipfort_inc_rel}/amdgcn")
append_path("LD_LIBRARY_PATH", pathJoin(base, "/lib"))
setenv("LIBS", "-L" .. pathJoin(base, "${_hipfort_lib_rel}") .. " -lhipfort-amdgcn")
setenv("HIPFORT_LIB", pathJoin(base, "${_hipfort_lib_rel}"))
setenv("HIPFORT_INC", pathJoin(base, "${_hipfort_inc_rel}"))
setenv("HIPFORT_FFLAGS", "-I" .. hipfort_mod)
append_path("FFLAGS",  "-I" .. hipfort_mod, " ")
append_path("FCFLAGS", "-I" .. hipfort_mod, " ")
EOF
      fi
      _chown_root root:root "${_hipfort_file}"
      ${_sudo} chmod 644 "${_hipfort_file}"
      echo "  + ${_hipfort_file}"
   else
      echo "  - hipfort skipped (no hipfort/amdgcn/hipfort.mod under ${_install_dir})"
   fi

   # ---------------- opencl ----------------------------------------------
   if [[ -d "${_install_dir}/opencl/bin" ]]; then
      local _opencl_file="${_mod_subdir}/opencl/${_version_label}${_ext}"
      ${_sudo} mkdir -p "${_mod_subdir}/opencl"
      if [ "${_tcl}" = "1" ]; then
      ${_sudo} tee "${_opencl_file}" >/dev/null <<EOF
#%Module
# ROCm OpenCL ${_version_label}  -- Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})
conflict opencl
module-whatis "ROCm OpenCL ${_version_label}"
set base ${_install_dir}/opencl
prepend-path PATH \$base/bin
EOF
      else
      ${_sudo} tee "${_opencl_file}" >/dev/null <<EOF
whatis("Name: ROCm OpenCL")
whatis("Built by: ${_leaf_name}@${_leaf_commit} (${_leaf_dirty})")
whatis("Version: ${_version_label}")
whatis("Category: AMD")
whatis("ROCm OpenCL")

local base = "${_install_dir}/opencl"

prepend_path("PATH", pathJoin(base, "bin"))
family("OpenCL")
EOF
      fi
      _chown_root root:root "${_opencl_file}"
      ${_sudo} chmod 644 "${_opencl_file}"
      echo "  + ${_opencl_file}"
   else
      echo "  - opencl skipped (no ${_install_dir}/opencl/bin)"
   fi
}

# ----------------------------------------------------------------------------
# emit_rocm_pc -- write a versioned pkg-config file into the SDK install tree:
#
#   ${install_dir}/lib/pkgconfig/rocm-<rocm_numeric>.pc
#
# The Cray cc/CC/ftn compiler wrappers resolve build/link flags for the
# `rocm-<ver>` product (registered in PE_PKGCONFIG_LIBS by the rocm-new
# modulefile) through pkg-config. Stock Cray ships these under
# /usr/lib64/pkgconfig via craypkg-gen, but (a) that tree is root-only, (b) it
# diverges between login and compute node images, and (c) it never carries a
# TheRock build's version. Shipping the .pc INSIDE the install tree (on shared
# storage) makes it visible identically on every node. This mirrors the
# craypkg-gen 1.3.37 output (e.g. /usr/lib64/pkgconfig/rocm-7.2.1.pc), but the
# roctracer include/lib dirs are advertised only when present (TheRock proper
# ships roctracer but no rocprofiler tree).
#
# Args (positional):
#   $1 install_dir    SDK install root, e.g. /nfsapps/opt/rocm-therock-7.13.0
#   $2 rocm_numeric   .info/version-derived numeric, e.g. 7.13.0
#
# Writes (honoring ${SUDO}): ${install_dir}/lib/pkgconfig/rocm-${rocm_numeric}.pc
# ----------------------------------------------------------------------------
emit_rocm_pc() {
   local _install_dir="$1"
   local _rocm="$2"
   if [[ -z "${_install_dir}" || -z "${_rocm}" ]]; then
      echo "ERROR: emit_rocm_pc: install_dir and rocm_numeric are required" >&2
      return 2
   fi
   local _sudo="${SUDO-sudo}"
   _chown_root() { [ -z "${_sudo}" ] && return 0; ${_sudo} chown "$@"; }

   local _pcdir="${_install_dir}/lib/pkgconfig"
   local _pcfile="${_pcdir}/rocm-${_rocm}.pc"
   ${_sudo} mkdir -p "${_pcdir}"

   # Feature-gate the roctracer dirs. Note: pkg-config variable refs (e.g.
   # ${includedir}) are escaped as \${...} so they stay literal in the file;
   # only the bash vars ${_install_dir}/${_rocm} expand.
   local _has_tracer=0
   [[ -d "${_install_dir}/include/roctracer" && -d "${_install_dir}/lib/roctracer" ]] && _has_tracer=1

   if [ "${_has_tracer}" = "1" ]; then
   ${_sudo} tee "${_pcfile}" >/dev/null <<EOF
# Generated by leaf_modulefile_helpers.sh:emit_rocm_pc to mirror craypkg-gen
# 1.3.37 output (e.g. /usr/lib64/pkgconfig/rocm-7.2.1.pc) for a TheRock install.
# Lets the Cray cc/CC/ftn wrappers resolve the rocm-${_rocm} product registered
# in PE_PKGCONFIG_LIBS by the rocm-new modulefile.

Name: rocm-${_rocm}
Version: ${_rocm}
Description: ROCm Toolkit (local TheRock build)

rocm_prefix=${_install_dir}
includedir=\${rocm_prefix}/include
libdir=\${rocm_prefix}/lib

tracer_includedir=\${rocm_prefix}/include/roctracer
tracer_libdir=\${rocm_prefix}/lib/roctracer

Cflags: -I\${includedir} -I\${tracer_includedir} -D__HIP_PLATFORM_AMD__
Libs: -L\${libdir} -L\${tracer_libdir} -lamdhip64
EOF
   else
   ${_sudo} tee "${_pcfile}" >/dev/null <<EOF
# Generated by leaf_modulefile_helpers.sh:emit_rocm_pc to mirror craypkg-gen
# 1.3.37 output for a TheRock install. Lets the Cray cc/CC/ftn wrappers resolve
# the rocm-${_rocm} product registered in PE_PKGCONFIG_LIBS by rocm-new.
# (roctracer not present in this dist -> not advertised.)

Name: rocm-${_rocm}
Version: ${_rocm}
Description: ROCm Toolkit (local TheRock build)

rocm_prefix=${_install_dir}
includedir=\${rocm_prefix}/include
libdir=\${rocm_prefix}/lib

Cflags: -I\${includedir} -D__HIP_PLATFORM_AMD__
Libs: -L\${libdir} -lamdhip64
EOF
   fi
   _chown_root root:root "${_pcfile}"
   ${_sudo} chmod 644 "${_pcfile}"
   echo "  + ${_pcfile} (roctracer=${_has_tracer})"
}

# ----------------------------------------------------------------------------
# emit_cray_prgenv_ecosystem -- write the Cray-style classic Tcl modules that
# expose a ROCm install the way stock Cray PrgEnv exposes the system ROCm, so
# it can be loaded with `module load PrgEnv-amd-new/<pe>-<rocm>` (or the new
# PrgEnv-cray-new/<pe>-<rocm>) after `module use <base_dir>`.
#
# Two trees are written:
#
# Under <base_dir> (the entry-point tree the operator exposes with
# `module use`, e.g. /shareddata/modules/base):
#   PrgEnv-amd-new/<pe>-<rocm>       PrgEnv-amd <pe> equivalent: loads stock
#                                    PrgEnv-amd/<pe> + the local amd-new/rocm-new.
#   PrgEnv-cray-new/<pe>-<rocm>      PrgEnv-cray <pe> + the local ROCm toolkit
#                                    (rocm-new only; keeps the Cray CCE
#                                    compilers, just makes ROCm/HIP available).
# Both PrgEnv modules self-prepend MODULEPATH with <rocm_pkg_dir> (so amd-new/
# rocm-new resolve) and <rocmplus_dir> (downstream packages), mirroring the
# base rocm modulefile.
#
# Under <rocm_pkg_dir> (the per-version toolkit tree, same dir as the
# per-package modules, e.g. /shareddata/modules/rocm-afar-23.2.1):
#   rocm-new/<rocm>                  ROCm toolkit (mirrors stock rocm/<sys>);
#                                    wires PKG_CONFIG_PATH at the in-tree
#                                    lib/pkgconfig so the .pc from emit_rocm_pc
#                                    is found by the craype wrappers.
#   amd-new/<rocm>                   AMD LLVM compiler (mirrors stock amd/<sys>);
#                                    pulls in the matching rocm-new.
#   amd/<rocm>, rocm/<rocm>          thin wrappers so bare `module load amd` /
#                                    `module load rocm` (incl. the one stock
#                                    PrgEnv-amd issues internally) resolve to
#                                    the -new modules.
#
# CC/CXX/FC are deliberately left UNSET (like stock amd/rocm): the craype
# cc/CC/ftn wrappers remain the compilers, driven by PE_ENV=AMD +
# CRAY_AMD_COMPILER_PREFIX.
#
# Args (positional):
#   $1 base_dir       entry-point module tree (PrgEnv-* go here), e.g.
#                     ${TOP_MODULE_PATH}/base
#   $2 rocm_pkg_dir   per-version toolkit tree (rocm-new/amd-new/amd/rocm go
#                     here; same dir as the per-package modules), e.g.
#                     ${TOP_MODULE_PATH}/rocm-afar-23.2.1
#   $3 rocmplus_dir   downstream rocmplus tree (only added to MODULEPATH by the
#                     PrgEnv modules; may not exist yet), e.g.
#                     ${TOP_MODULE_PATH}/rocmplus-afar-23.2.1-7.13.0
#   $4 rocm_tag       version tag used in the modulefile basenames, e.g.
#                     afar-23.2.1 (afar), 7.12.0 (therock), 7.2.3 (numeric)
#   $5 install_dir    SDK install root, e.g. /shareddata/opt/rocm-afar-23.2.1
#   $6 pe_version     stock PrgEnv version to wrap, e.g. 8.7.0
#   $7 leaf_name      basename of the caller (for provenance comment)
#   $8 leaf_commit    short git sha of the caller (12 chars or "unknown")
#   $9 leaf_dirty     "clean" / "dirty" / "unknown"
#  $10 rocm_numeric   OPTIONAL .info/version-derived numeric, e.g. 7.14.0.
#                     Defaults to ${rocm_tag}. This is decoupled from rocm_tag
#                     ($4) on purpose: AFAR drops are keyed on a non-numeric tag
#                     (afar-23.3.0) for the module basenames, but the Cray
#                     craype cc/CC/ftn wrappers need a NUMERIC version both to
#                     (a) select the compatible cray-mpich/cray-libsci
#                     gencompiler tree (CRAY_AMD_COMPILER_VERSION; only amd/7.0
#                     ships, so the major must be 7) and to (b) resolve the
#                     rocm-<numeric>.pc product emitted by emit_rocm_pc. Passing
#                     the tag here (the old behavior) made the wrappers abort
#                     with "Unable to find cray-mpich libraries compatible with
#                     amd/<tag>" and leave virtual:world's rocm product
#                     unresolved. For numeric/therock drops tag==numeric, so the
#                     default keeps them unchanged.
# ----------------------------------------------------------------------------
emit_cray_prgenv_ecosystem() {
   local _base_dir="$1"
   local _pkg_dir="$2"
   local _plus_dir="$3"
   local _rocm="$4"
   local _install="$5"
   local _pe="$6"
   local _leaf_name="$7"
   local _leaf_commit="$8"
   local _leaf_dirty="$9"
   local _rocm_numeric="${10:-$4}"

   if [[ -z "${_base_dir}" || -z "${_pkg_dir}" || -z "${_plus_dir}" || \
         -z "${_rocm}"     || -z "${_install}" || -z "${_pe}"       || \
         -z "${_leaf_name}" || -z "${_leaf_commit}" || -z "${_leaf_dirty}" ]]; then
      echo "ERROR: emit_cray_prgenv_ecosystem: args 1-9 are required" >&2
      return 2
   fi

   local _sudo="${SUDO-sudo}"
   _chown_root() { [ -z "${_sudo}" ] && return 0; ${_sudo} chown "$@"; }
   local _prov="${_leaf_name}@${_leaf_commit} (${_leaf_dirty})"

   # MPI family the generated PrgEnv-amd-new layers on top of the Cray PE.
   # "mpich" (default): the AMD-compiler env loads the from-source MPICH
   # wrappers (amdflang cannot read cray-mpich's classic-Flang mpi.mod), so the
   # PrgEnv-amd-new modulefile gets the mpich-wrappers load/unload block.
   # "openmpi" (or any non-mpich value): the env is OpenMPI-based, which already
   # ships an amdflang-compatible mpi.mod, so we OMIT the mpich-wrappers block
   # entirely (and the build step is skipped, see build_and_emit_mpich_wrappers).
   local _mpi_family; _mpi_family="$(echo "${MPI_FAMILY:-mpich}" | tr '[:upper:]' '[:lower:]')"

   # Basenames for the PrgEnv modules' MODULEPATH self-wiring. The PrgEnv files
   # live at <base_dir>/PrgEnv-*-new/<pe>-<rocm>, so three `dirname`s up from a
   # loaded file is the module root (TOP_MODULE_PATH); joining the basenames
   # keeps the tree relocatable (matches the base rocm modulefile pattern).
   local _pkg_base;  _pkg_base="$(basename "${_pkg_dir}")"
   local _plus_base; _plus_base="$(basename "${_plus_dir}")"
   # PrgEnv-cray-new gets its OWN downstream tree (rocmplus-cray-<ver>) instead of
   # the amd-new one (${_plus_base}): the shared rocmplus tree holds packages
   # built with the AMD compiler + the from-source mpich-wrappers (amdflang-format
   # mpi.mod), which are the wrong ABI/MPI for CCE+cray-mpich. The cray tree is
   # initially empty (cray-new uses cray-mpich/cray-libsci from stock PrgEnv-cray);
   # a future CCE/cray-mpich rocmplus sweep can populate it.
   local _plus_cray_base="rocmplus-cray-${_plus_base#rocmplus-}"
   local _plus_cray_dir; _plus_cray_dir="$(dirname "${_plus_dir}")/${_plus_cray_base}"

   # amd-wrapper unload lines for the PrgEnv-amd-new remove path. Stock
   # PrgEnv-amd resolves its compiler via `module load amd` (bare, default) on a
   # clean load, but via a *versioned* `module load amd/<CADV>` once
   # CRAY_AMD_COMPILER_VERSION is already in the environment (e.g. during a
   # PrgEnv-amd-new -> PrgEnv-amd-new swap). When the module tag differs from the
   # numeric CADV (AFAR drops: tag afar-23.2.1, CADV 7.13.0) we ship BOTH an
   # amd/<tag> and an amd/<numeric> wrapper (below), so the remove path must be
   # able to unload whichever one stock PrgEnv-amd loaded.
   local _amd_unload="    if {[is-loaded amd/${_rocm}]}      { module unload amd/${_rocm} }"
   if [ "${_rocm_numeric}" != "${_rocm}" ]; then
      _amd_unload="${_amd_unload}
    if {[is-loaded amd/${_rocm_numeric}]} { module unload amd/${_rocm_numeric} }"
   fi

   # ── Suppress a global "general-package" MODULEPATH entry ─────────────
   # When the per-version hierarchical ROCm trees (${_pkg_base}/,
   # ${_plus_base}/) are on MODULEPATH, a sibling global modulefiles dir
   # (default /shared/apps/modules/rhel9/modulefiles) can shadow them: a
   # bare `module load rocm-new` / `mpich-wrappers` / ... may resolve to the
   # global default instead of the local version-matched tree. Drop it from
   # MODULEPATH on load via remove-path (emitted right after the per-version
   # prepend-path lines in each PrgEnv). remove-path is:
   #   * a no-op when the path is absent  -> cross-system safe; and
   #   * a no-op on unload (Cray Environment Modules 3.2.11 treats
   #     module use/unuse/remove-path as load-only -- it does NOT re-add a
   #     removed path), so the dir is not auto-restored. That is acceptable:
   #     the bare system re-exposes it at the next login.
   # Configurable via SUPPRESS_MODULEPATH; empty disables the line entirely
   # (byte-identical to prior behavior).
   local _suppress_mp="${SUPPRESS_MODULEPATH-/shared/apps/modules/rhel9/modulefiles}"
   local _mp_suppress_line=""
   if [ -n "${_suppress_mp}" ]; then
      _mp_suppress_line="$(cat <<TCL
# Prefer the hierarchical per-version ROCm trees just prepended over the global
# general-package modulefiles dir, so a bare \`module load rocm-new\`/... here
# resolves to the local version-matched tree, not that dir's default.
# remove-path: no-op when absent (cross-system safe) and no-op on unload
# (load-only in Modules 3.2.11), so the dir is not auto-restored.
remove-path MODULEPATH ${_suppress_mp}
TCL
)"
      echo "[cray prgenv ecosystem] suppressing MODULEPATH entry on load: ${_suppress_mp}"
   fi

   # ── Requested PrgEnv flavor(s) ───────────────────────────────────────
   # PRGENV_FLAVORS is a space-separated list of which PrgEnv-*-new flavors to
   # emit. Default "amd-new cray-new" preserves the historical behavior (both
   # flavors emitted from one call) for the extract-sweep / build-host callers. The
   # Cray --program-environments path sets it per token so a lone PrgEnv-cray-new
   # request does not also create PrgEnv-amd-new. Tokens are matched leniently
   # (accepting both "amd-new" and the full "PrgEnv-amd-new" form).
   local _flavors="${PRGENV_FLAVORS:-amd-new cray-new}"
   # "none" is an explicit opt-out: the caller wants the rocm SDK + base/per-
   # package modulefiles installed but NO Cray PrgEnv ecosystem (e.g. the
   # OpenMPI flavors, which are a work-in-progress and emit their own modules
   # later). Skip cleanly rather than erroring.
   if [ "${_flavors}" = "none" ]; then
      echo "[cray prgenv ecosystem] PRGENV_FLAVORS=none -> skipping PrgEnv ecosystem emission"
      return 0
   fi
   local _want_amd=0 _want_cray=0 _flv
   for _flv in ${_flavors}; do
      case "${_flv}" in
         amd-new|PrgEnv-amd-new)   _want_amd=1 ;;
         cray-new|PrgEnv-cray-new) _want_cray=1 ;;
      esac
   done
   if [ "${_want_amd}" = "0" ] && [ "${_want_cray}" = "0" ]; then
      echo "ERROR: emit_cray_prgenv_ecosystem: PRGENV_FLAVORS='${_flavors}' selects neither amd-new nor cray-new" >&2
      return 2
   fi

   echo "[cray prgenv ecosystem] flavors  : ${_flavors}  (amd-new=${_want_amd}, cray-new=${_want_cray})"
   echo "[cray prgenv ecosystem] base dir : ${_base_dir}  (PrgEnv-amd-new, PrgEnv-cray-new)"
   echo "[cray prgenv ecosystem] pkg  dir : ${_pkg_dir}  (rocm-new, amd-new, amd, rocm)"
   echo "[cray prgenv ecosystem] plus dir : ${_plus_dir}  (MODULEPATH only)"
   echo "[cray prgenv ecosystem] rocm=${_rocm}  pe=${_pe}  (sudo='${_sudo}')"

   # rocm-new + the bare rocm wrapper are always needed (both flavors load
   # rocm-new). The amd-new compiler module + amd wrappers + PrgEnv-amd-new are
   # only created for the amd-new flavor; PrgEnv-cray-new only for cray-new.
   ${_sudo} mkdir -p "${_pkg_dir}/rocm-new" "${_pkg_dir}/rocm"
   [ "${_want_amd}" = "1" ]  && ${_sudo} mkdir -p "${_pkg_dir}/amd-new" "${_pkg_dir}/amd" "${_base_dir}/PrgEnv-amd-new"
   [ "${_want_cray}" = "1" ] && ${_sudo} mkdir -p "${_base_dir}/PrgEnv-cray-new"

   # ---------------- rocm-new/<rocm> ---------------------------------------
   local _f="${_pkg_dir}/rocm-new/${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# rocm-new/${_rocm}  -- Built by: ${_prov}
#
# Mirrors the stock Cray rocm/<sys> module but points at the local TheRock
# ${_rocm} install. Classic Tcl (the Cray PE login nodes here run classic
# Environment Modules, not Lmod). Paths the TheRock dist does not ship (rocprofiler) are guarded so
# we never advertise a non-existent directory.

# Self-conflict only. We intentionally do NOT \`conflict rocm\`: the sibling
# \`rocm\` modulefile in this tree is a thin wrapper that loads THIS module, and
# \`conflict rocm\` would make that wrapper self-conflict.
conflict rocm-new

proc ModulesHelp {} {
    puts stderr "Local TheRock ROCm ${_rocm} toolkit (mirrors Cray rocm/<sys>)."
}

module-whatis "Local TheRock ROCm ${_rocm} toolkit: system paths + variables."

## template variables ##
set MOD_LEVEL         ${_rocm}
set AMD_CURPATH       ${_install}
# Stock Cray rocm modules point PKG_CONFIG at /usr/lib64/pkgconfig, but that
# tree is root-only, diverges between login and compute node images, and has no
# rocm-${_rocm_numeric}.pc. We ship rocm-${_rocm_numeric}.pc inside the install
# tree (lib/pkgconfig, via emit_rocm_pc) and point PKG_CONFIG_PATH there so the
# craype cc/CC/ftn wrappers can resolve the \`rocm-${_rocm_numeric}\` product.
# NOTE: the pkg-config product is keyed on the NUMERIC version (matching the
# rocm-<numeric>.pc emit_rocm_pc writes), NOT the module tag (\$MOD_LEVEL): for
# AFAR drops MOD_LEVEL is a non-numeric tag (e.g. afar-23.3.0) and a
# rocm-<tag>.pc is never emitted, so registering rocm-\$MOD_LEVEL here would
# leave virtual:world's rocm product unresolvable.
set PKG_CONFIG_PREFIX \$AMD_CURPATH/lib

# CPE variables
set CPE_PRODUCT_NAME      CRAY_ROCM
set CPE_PKGCONFIG_LIB     rocm-${_rocm_numeric}
set CPE_PKGCONFIG_PATH    \$PKG_CONFIG_PREFIX/pkgconfig

# AMD paths used below
set AMD_LIB           \$AMD_CURPATH/lib
set AMD_BIN           \$AMD_CURPATH/bin
set AMD_INCLUDE       \$AMD_CURPATH/include
set AMD_MAN           \$AMD_CURPATH/share/man
set AMD_ROCT_LIB      \$AMD_CURPATH/lib/roctracer
set AMD_ROCT_INCLUDE  \$AMD_CURPATH/include/roctracer
set AMD_HIP_CMAKE     \$AMD_CURPATH/lib/cmake/hip
set AMD_HIP_INCLUDE   \$AMD_CURPATH/include/hip

## environment modifications ##

# craype uses CRAY_ROCM_DIR to find the ROCm install
setenv CRAY_ROCM_DIR      \$AMD_CURPATH
setenv CRAY_ROCM_PREFIX   \$AMD_CURPATH
setenv CRAY_ROCM_VERSION  \$MOD_LEVEL
setenv ROCM_PATH          \$AMD_CURPATH
setenv HIP_LIB_PATH       \$AMD_LIB

prepend-path PATH         \$AMD_BIN
if {[file isdirectory \$AMD_MAN]} { prepend-path MANPATH \$AMD_MAN }
if {[file isdirectory \$AMD_HIP_CMAKE]} { prepend-path CMAKE_PREFIX_PATH \$AMD_HIP_CMAKE }

# perftools include opts -- only advertise dirs that exist in the TheRock dist
set inc_opts "-I\$AMD_INCLUDE"
if {[file isdirectory \$AMD_ROCT_INCLUDE]} { append inc_opts " -I\$AMD_ROCT_INCLUDE" }
if {[file isdirectory \$AMD_HIP_INCLUDE]}  { append inc_opts " -I\$AMD_HIP_INCLUDE" }
append inc_opts " -D__HIP_PLATFORM_AMD__"
setenv CRAY_ROCM_INCLUDE_OPTS \$inc_opts

set post_link "-L\$AMD_LIB"
if {[file isdirectory \$AMD_ROCT_LIB]} { append post_link " -L\$AMD_ROCT_LIB" }
append post_link " -lamdhip64"
setenv CRAY_ROCM_POST_LINK_OPTS \$post_link

prepend-path LD_LIBRARY_PATH    \$AMD_LIB
if {[file isdirectory \$AMD_ROCT_LIB]} { prepend-path LD_LIBRARY_PATH \$AMD_ROCT_LIB }

# Add to the current CPE product list
append-path PE_PRODUCT_LIST     \$CPE_PRODUCT_NAME
prepend-path PKG_CONFIG_PATH    \$CPE_PKGCONFIG_PATH
prepend-path PE_PKGCONFIG_LIBS  \$CPE_PKGCONFIG_LIB
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"

   # ---------------- amd-new/<rocm> (amd-new flavor only) ------------------
   if [ "${_want_amd}" = "1" ]; then
   _f="${_pkg_dir}/amd-new/${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# amd-new/${_rocm}  -- Built by: ${_prov}
#
# AMD LLVM compiler from the local TheRock ${_rocm} install. Mirrors the stock
# Cray amd/<sys> compiler module.
#
# IMPORTANT: like stock amd/<sys>, this module deliberately does NOT set
# CC/CXX/FC. Under PrgEnv-amd the craype wrappers (cc, CC, ftn) are the
# compilers; they locate the AMD LLVM toolchain via PE_ENV=AMD +
# CRAY_AMD_COMPILER_PREFIX (set below). Setting CC/CXX/FC would bypass them.

# Self-conflict only (the sibling \`amd\` wrapper loads THIS module).
conflict amd-new

module-whatis "AMD LLVM Compiler (local TheRock ${_rocm}); mirrors amd/<sys>."

set ROCM_NEW ${_install}

prepend-path PATH                \$ROCM_NEW/bin
# Deliberately do NOT export \$ROCM_NEW/llvm/include onto C_INCLUDE_PATH /
# CPLUS_INCLUDE_PATH: that tree carries the compiler's bundled libc++ (c++/v1)
# plus its whole internal header set. clang finds those via its own driver/
# resource-dir; exposing them globally injects a second C++ stdlib into every
# compile, which collides with the OS libstdc++ pinned via --gcc-install-dir
# (and, in mixed SDK+compiler trees like afar-on-therock, with a different
# LLVM's libc++) and corrupts the clang frontend. Keep one stdlib only.
prepend-path CMAKE_PREFIX_PATH   \$ROCM_NEW
setenv ROCM_COMPILER_PATH        \$ROCM_NEW/llvm
setenv ROCM_COMPILER_VERSION     ${_rocm}
setenv CRAY_AMD_COMPILER_PREFIX  \$ROCM_NEW
# CRAY_AMD_COMPILER_VERSION must be the NUMERIC version, not the module tag: the
# craype cc/CC/ftn wrappers use it to pick the compatible cray-mpich/cray-libsci
# gencompiler tree (only amd/7.0 ships, so the major must be 7). A non-numeric
# tag (e.g. afar-23.3.0) matches nothing and the wrapper aborts with "Unable to
# find cray-mpich libraries compatible with amd/<tag>". The actual compiler is
# still located via CRAY_AMD_COMPILER_PREFIX, so advertising the SDK numeric
# here is purely for Cray library selection. (tag==numeric for therock drops.)
setenv CRAY_AMD_COMPILER_VERSION ${_rocm_numeric}
# Cray-native: make the ftn/cc/CC wrappers drive the new LLVM amdflang/amdclang
# (unset would fall back to flang-classic and emit an 'Unrecognized' warning).
setenv AMD_COMPILER_TYPE         DEFAULT
# Deliberately do NOT put \$ROCM_NEW/llvm/lib on LD_LIBRARY_PATH: it holds the
# compiler's own libLLVM/libclang-cpp, which the clang/amdclang binaries already
# locate via their RUNPATH (\$ORIGIN/../lib). Exposing it globally is redundant
# in a self-consistent tree, but in a mixed SDK+compiler env (afar compiler on
# the therock SDK) it makes a DIFFERENT LLVM's libLLVM win over the SDK clang's
# RUNPATH (LD_LIBRARY_PATH beats RUNPATH), dlopen'ing a mismatched libLLVM into
# the clang driver -> heap corruption ("corrupted size vs. prev_size") crash.
# \$ROCM_NEW/lib (HIP runtime) is harmless and kept.
prepend-path LD_LIBRARY_PATH     \$ROCM_NEW/lib

# Bring in the matching ROCm ${_rocm} runtime so loading the compiler also sets
# the ROCm paths. Swap out any already-loaded stock rocm; else load ours.
# Guarded on load/switch2 so it is a no-op in whatis/display modes.
if {[module-info mode load] || [module-info mode switch2]} {
    if {[is-loaded rocm]} {
        module swap rocm rocm-new/${_rocm}
    } elseif {![is-loaded rocm-new/${_rocm}]} {
        module load rocm-new/${_rocm}
    }
}
if {[module-info mode remove] || [module-info mode switch1]} {
    if {[is-loaded rocm-new/${_rocm}]} { module unload rocm-new/${_rocm} }
}
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"
   fi   # _want_amd (amd-new/<rocm>)

   # mpich-wrappers load/unload Tcl injected into PrgEnv-amd-new below. Present
   # only for the MPICH family; empty (omitted) for OpenMPI-based PrgEnvs, which
   # do not need the from-source amdflang MPICH wrappers. $(cat <<...) strips the
   # trailing newline, so each fragment occupies its own line in the heredoc
   # (an empty fragment just leaves a harmless blank line in the Tcl).
   local _mw_remove="" _mw_load=""
   case "${_mpi_family}" in
      mpich|cray-mpich|"")
         _mw_remove="$(cat <<'TCL'
    # Unload any auto-loaded mpich-wrappers by its exact loaded name
    # (scanned from LOADEDMODULES): a bare 'module unload mpich-wrappers'
    # does not resolve a versioned module in switch1 mode under Cray PE
    # Environment Modules 3.2.11.
    if {[info exists ::env(LOADEDMODULES)]} {
        foreach _lm [split $::env(LOADEDMODULES) ":"] {
            if {[string match "mpich-wrappers/*" $_lm]} { module unload $_lm }
        }
    }
TCL
)"
         _mw_load="$(cat <<TCL
    # amdflang (amdflang-new) cannot read cray-mpich's classic-Flang
    # "V34" mpi.mod, so this AMD-compiler env loads the from-source MPICH
    # wrappers (built with FC=amdflang) that ship an amdflang-format
    # mpi.mod. The wrapper lives under <this rocmplus tree>/mpich-wrappers
    # (added to MODULEPATH above). Its version token differs across
    # regular/therock/afar trees (numeric ROCm version, not the PrgEnv
    # tag), so we discover whatever single build is present rather than
    # hardcode a name -- and we probe the file first, because the Cray PE
    # Environment Modules 3.2.11 does NOT let 'catch' swallow a
    # missing-module error. No-op when none was built (non-Cray, OpenMPI,
    # matching-Fortran, etc.).
    set _mw_dir \$_modroot/${_plus_base}/mpich-wrappers
    if {[file isdirectory \$_mw_dir]} {
        foreach _mw [lsort [glob -nocomplain -tails -directory \$_mw_dir *]] {
            if {[string match ".*" \$_mw]} { continue }
            if {![is-loaded mpich-wrappers/\$_mw]} { module load mpich-wrappers/\$_mw }
            break
        }
    }
TCL
)"
         ;;
      *)
         echo "[cray prgenv ecosystem] MPI_FAMILY='${_mpi_family}' -> PrgEnv-amd-new omits the mpich-wrappers block"
         ;;
   esac

   # ---------------- PrgEnv-amd-new/<pe>-<rocm> (amd-new flavor only) ------
   if [ "${_want_amd}" = "1" ]; then
   _f="${_base_dir}/PrgEnv-amd-new/${_pe}-${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# PrgEnv-amd-new/${_pe}-${_rocm}  -- Built by: ${_prov}
#
# A "PrgEnv-amd/${_pe} equivalent" that brings up the standard Cray AMD
# programming environment (PE_ENV=AMD, the craype cc/CC/ftn wrappers,
# cray-mpich, cray-libsci, ...) and then specializes the compiler + ROCm to
# the local ${_rocm} install:
#
#     amd  -> amd-new/${_rocm}     (AMD LLVM compiler from ${_rocm})
#     rocm -> rocm-new/${_rocm}    (ROCm toolkit from ${_rocm})
#
# It loads the stock PrgEnv-amd/${_pe} (so all the Cray PE wiring is inherited
# verbatim) and then swaps in the two -new modules.
#
# CC/CXX/FC are deliberately left UNSET: the Cray wrappers cc/CC/ftn remain the
# compilers (driven via PE_ENV=AMD + CRAY_AMD_COMPILER_PREFIX).
#
# Use it like any Cray PrgEnv, by swapping out the active one:
#     module use ${_base_dir}
#     module swap PrgEnv-cray PrgEnv-amd-new/${_pe}-${_rocm}

module-whatis "PrgEnv-amd ${_pe} specialized to local amd-new/${_rocm} + rocm-new/${_rocm}."

# Programming-environment policy: the craype cc/CC/ftn wrappers MUST drive the
# new LLVM amdflang/amdclang and NEVER fall back to flang-classic. The
# amd-new/${_rocm} compiler module loaded below also sets this, but pinning it
# here at the PE level guarantees the policy holds regardless of the compiler
# module's load order. flang-classic links its Fortran runtime DYNAMICALLY
# (NEEDED libflang.so / libpgmath.so), so any binary built with it then needs
# those .so at run time -- a path the amdflang-new runtime does not expose
# (the "libpgmath.so / libflang.so: cannot open shared object file" failures).
# flang-new links that runtime statically, so binaries are self-contained.
# setenv auto-inverts on unload/switch, mirroring the amd-new module.
setenv AMD_COMPILER_TYPE DEFAULT

# Mutually exclusive with the other programming environments. We intentionally
# do NOT conflict PrgEnv-amd, because we load it internally to inherit its PE
# wiring.
conflict PrgEnv-amd-new
conflict PrgEnv-cray-new
conflict PrgEnv-cray
conflict PrgEnv-aocc
conflict PrgEnv-gnu
conflict PrgEnv-intel
conflict PrgEnv-nvidia

set _self    [file normalize \${ModulesCurrentModulefile}]
set _modroot [file dirname [file dirname [file dirname \$_self]]]

# During \`module swap A PrgEnv-amd-new\`, this file is evaluated in mode
# "switch2" (not "load"); during \`module swap PrgEnv-amd-new B\` it is "switch1"
# (not "remove"). Treat both pairs the same -- this mirrors stock PrgEnv-amd.
set _do_load   [expr {[module-info mode load]   || [module-info mode switch2]}]
set _do_remove [expr {[module-info mode remove] || [module-info mode switch1]}]

# REMOVE/switch1 path runs BEFORE the MODULEPATH prepend below. On unload the
# prepend-path lines auto-invert to removals that execute at their textual
# position, so keeping the unloads above them means the per-version tree is
# still on MODULEPATH while we unload the amd/amd-new/rocm-new modules that live
# in it. (If the tree were dropped first, these unloads fail with ERROR:105
# "Unable to locate a modulefile" and leave the old toolchain dangling in
# LOADEDMODULES -- which also cascades into the incoming PrgEnv-amd 'module load
# amd' on a PrgEnv-amd-new -> PrgEnv-amd-new swap.)
if {\$_do_remove} {
${_mw_remove}
    if {[is-loaded rocm-new/${_rocm}]} { module unload rocm-new/${_rocm} }
    # Unload the rocm/${_rocm} alias loaded on the load path (see below).
    # Mirrors the amd-new -> amd alias unload order; the alias's auto-inverse
    # \`module unload rocm-new/${_rocm}\` is then a no-op since rocm-new was just
    # unloaded above.
    if {[is-loaded rocm/${_rocm}]}     { module unload rocm/${_rocm} }
    if {[is-loaded amd-new/${_rocm}]}  { module unload amd-new/${_rocm} }
${_amd_unload}
    if {[is-loaded PrgEnv-amd]}        { module unload PrgEnv-amd/${_pe} }
}

# MODULEPATH self-wiring: expose the per-version toolkit tree (so amd-new/
# rocm-new resolve) and the downstream rocmplus tree. Relative to the module
# root (three dirnames up from this file == the dir holding ${_pkg_base}/),
# so the whole tree stays relocatable. Unconditional (mirrors the base rocm
# modulefile): on load it adds the tree before the load block below; on unload
# it auto-inverts to a removal that runs after the remove block above.
prepend-path MODULEPATH \$_modroot/${_pkg_base}
prepend-path MODULEPATH \$_modroot/${_plus_base}
${_mp_suppress_line}
if {\$_do_load} {
    # Stock AMD PrgEnv: PE_ENV=AMD + craype wrappers + cray-mpich/libsci. Its
    # internal \`module load amd\` resolves (via the amd/${_rocm} wrapper in the
    # tree just added to MODULEPATH) to amd-new/${_rocm}, so the compiler it
    # brings in is the local one.
    if {![is-loaded PrgEnv-amd]} {
        module load PrgEnv-amd/${_pe}
    }
    # Belt-and-suspenders: ensure the local compiler is loaded even if a future
    # PrgEnv-amd stops auto-loading a compiler. amd-new/${_rocm} itself brings
    # in the matching rocm-new/${_rocm} runtime, so rocm is not handled here.
    if {![is-loaded amd-new/${_rocm}]} {
        module load amd-new/${_rocm}
    }
    # Final guard: if something unusual left the stock rocm loaded, swap it.
    if {[is-loaded rocm]} {
        module swap rocm rocm-new/${_rocm}
    } elseif {![is-loaded rocm-new/${_rocm}]} {
        module load rocm-new/${_rocm}
    }
    # Also load the rocm/${_rocm} ALIAS so BOTH the alias name and the real
    # rocm-new/${_rocm} appear in LOADEDMODULES, mirroring how the internal
    # \`module load amd\` leaves both amd/${_rocm} and amd-new/${_rocm} loaded.
    # Consumer modulefiles in the rocmplus tree declare
    # \`prereq rocm-new/${_rocm} rocm/${_rocm}\`, which under the compute nodes'
    # Cray PE Environment Modules 3.2.11 requires ALL listed modules (AND;
    # 3.2.11 has no prereq-any), so the rocm/${_rocm} half must be present too.
    # The alias body just (re)loads rocm-new/${_rocm} -- a no-op here since it is
    # already loaded above. (On Modules 4.x/5.x prereq is ANY-of, so this is
    # merely redundant, not harmful.)
    if {![is-loaded rocm/${_rocm}]} {
        module load rocm/${_rocm}
    }
${_mw_load}
}
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"
   fi   # _want_amd (PrgEnv-amd-new)

   # ---------------- PrgEnv-cray-new/<pe>-<rocm> (cray-new flavor only) ---
   # Like stock PrgEnv-cray/<pe> (the Cray CCE compilers cc/CC/ftn stay the
   # compilers) but with the local ROCm ${_rocm} toolkit made available via
   # rocm-new/${_rocm} -- i.e. the SAME ROCm files PrgEnv-amd-new pulls in
   # through amd-new, minus the AMD LLVM compiler swap. Use PrgEnv-amd-new if
   # you want the AMD compiler instead of CCE.
   if [ "${_want_cray}" = "1" ]; then
   # Ensure the (initially empty) cray-only downstream tree exists + is
   # traversable so the PrgEnv-cray-new MODULEPATH prepend below resolves and a
   # future CCE/cray-mpich rocmplus sweep can populate it.
   ${_sudo} mkdir -p "${_plus_cray_dir}"
   ${_sudo} chmod 755 "${_plus_cray_dir}"
   _f="${_base_dir}/PrgEnv-cray-new/${_pe}-${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# PrgEnv-cray-new/${_pe}-${_rocm}  -- Built by: ${_prov}
#
# A "PrgEnv-cray/${_pe} equivalent" that brings up the standard Cray
# programming environment with the CCE compilers (PE_ENV=CRAY, cc/CC/ftn ->
# craycc/crayCC/crayftn, cray-mpich, cray-libsci, ...) and then adds the local
# ROCm ${_rocm} toolkit:
#
#     rocm -> rocm-new/${_rocm}    (ROCm toolkit from ${_rocm})
#
# It loads the stock PrgEnv-cray/${_pe} (so all the Cray PE wiring is inherited
# verbatim) and then loads rocm-new/${_rocm}. The CCE compilers are left in
# place -- this is the Cray-compiler-plus-ROCm environment. (For the AMD LLVM
# compiler use PrgEnv-amd-new/${_pe}-${_rocm}.)
#
# Use it like any Cray PrgEnv, by swapping out the active one:
#     module use ${_base_dir}
#     module swap PrgEnv-cray PrgEnv-cray-new/${_pe}-${_rocm}

module-whatis "PrgEnv-cray ${_pe} + local ROCm rocm-new/${_rocm} toolkit (CCE compilers)."

# Mutually exclusive with the other programming environments. We intentionally
# do NOT conflict PrgEnv-cray, because we load it internally to inherit its PE
# wiring.
conflict PrgEnv-cray-new
conflict PrgEnv-amd
conflict PrgEnv-amd-new
conflict PrgEnv-aocc
conflict PrgEnv-gnu
conflict PrgEnv-intel
conflict PrgEnv-nvidia

set _self    [file normalize \${ModulesCurrentModulefile}]
set _modroot [file dirname [file dirname [file dirname \$_self]]]

# swap2/load and swap1/remove handled the same, mirroring stock PrgEnv-cray.
set _do_load   [expr {[module-info mode load]   || [module-info mode switch2]}]
set _do_remove [expr {[module-info mode remove] || [module-info mode switch1]}]

# REMOVE/switch1 runs BEFORE the MODULEPATH prepend below so the per-version
# tree is still on MODULEPATH while we unload rocm-new (which lives in it). On
# unload the prepend-path lines auto-invert to removals at their textual
# position -- i.e. after this block -- so the unload resolves cleanly instead
# of failing with ERROR:105 and leaving rocm-new dangling in LOADEDMODULES.
if {\$_do_remove} {
    if {[is-loaded rocm-new/${_rocm}]} { module unload rocm-new/${_rocm} }
    if {[is-loaded PrgEnv-cray]}       { module unload PrgEnv-cray/${_pe} }
}

# MODULEPATH self-wiring (relative -> relocatable). The rocm-new toolkit lives
# in ${_pkg_base}; the downstream tree is the cray-only ${_plus_cray_base}
# (NOT the amd-new ${_plus_base}, whose packages are built with the AMD compiler
# + mpich-wrappers and are the wrong ABI/MPI for CCE+cray-mpich). cray-new uses
# cray-mpich/cray-libsci from the stock PrgEnv-cray inherited below.
prepend-path MODULEPATH \$_modroot/${_pkg_base}
prepend-path MODULEPATH \$_modroot/${_plus_cray_base}
${_mp_suppress_line}

if {\$_do_load} {
    if {![is-loaded PrgEnv-cray]} {
        module load PrgEnv-cray/${_pe}
    }
    # Add the local ROCm toolkit (rocm-new). Swap out any stock rocm; else load.
    if {[is-loaded rocm]} {
        module swap rocm rocm-new/${_rocm}
    } elseif {![is-loaded rocm-new/${_rocm}]} {
        module load rocm-new/${_rocm}
    }
}
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"
   fi   # _want_cray (PrgEnv-cray-new)

   # ---------------- amd/<rocm> (thin wrapper, amd-new flavor only) --------
   if [ "${_want_amd}" = "1" ]; then
   _f="${_pkg_dir}/amd/${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# amd/${_rocm}  -- Built by: ${_prov}
#
# Thin wrapper so that \`module load amd\` resolves to the local TheRock compiler
# amd-new/${_rocm}. This includes the bare \`module load amd\` that stock
# PrgEnv-amd issues internally. Lives in the prepended cray module tree, so it
# wins over the stock /opt/modulefiles/amd (which has no default version and
# would error).
#
module-whatis "Alias for amd-new/${_rocm} (local TheRock AMD LLVM compiler)."
module load amd-new/${_rocm}
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"

   # ---------------- amd/<numeric> (thin wrapper, AFAR only) ---------------
   # When the module tag differs from the numeric CADV (AFAR drops: tag
   # afar-23.2.1, CRAY_AMD_COMPILER_VERSION 7.13.0), stock PrgEnv-amd issues a
   # *versioned* `module load amd/<numeric>` whenever CRAY_AMD_COMPILER_VERSION
   # is already set in the environment (e.g. on a PrgEnv-amd-new -> PrgEnv-amd-new
   # swap). Ship an amd/<numeric> wrapper under that name so the versioned load
   # resolves -- mirroring how the numeric trees name their wrapper to match
   # their CADV. Both wrappers resolve to the same amd-new module.
   if [ "${_rocm_numeric}" != "${_rocm}" ]; then
      _f="${_pkg_dir}/amd/${_rocm_numeric}"
      ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# amd/${_rocm_numeric}  -- Built by: ${_prov}
#
# Numeric-CADV alias for amd-new/${_rocm}. Stock PrgEnv-amd/${_pe}, once
# CRAY_AMD_COMPILER_VERSION (=${_rocm_numeric}) is set in the environment,
# issues a versioned \`module load amd/${_rocm_numeric}\` instead of the bare
# \`module load amd\`; this wrapper must exist under that name so the load
# resolves. The sibling amd/${_rocm} wrapper resolves to the same module.
#
module-whatis "Alias for amd-new/${_rocm} (local TheRock AMD LLVM compiler)."
module load amd-new/${_rocm}
EOF
      _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"
   fi
   fi   # _want_amd (amd/<rocm> + amd/<numeric> wrappers)

   # ---------------- rocm/<rocm> (thin wrapper, always) --------------------
   _f="${_pkg_dir}/rocm/${_rocm}"
   ${_sudo} tee "${_f}" >/dev/null <<EOF
#%Module
#
# rocm/${_rocm}  -- Built by: ${_prov}
#
# Thin wrapper so that \`module load rocm\` resolves to the local TheRock toolkit
# rocm-new/${_rocm}. Lives in the prepended cray module tree, so it wins over
# the stock /opt/modulefiles/rocm. (To replace an already-loaded stock rocm,
# swap it: \`module swap rocm rocm/${_rocm}\`.)
#
module-whatis "Alias for rocm-new/${_rocm} (local TheRock ROCm ${_rocm} toolkit)."
module load rocm-new/${_rocm}
EOF
   _chown_root root:root "${_f}"; ${_sudo} chmod 644 "${_f}"; echo "  + ${_f}"
}

# ----------------------------------------------------------------------------
# make_world_readable -- make an install/module tree readable (and dirs
# traversable) by group + others. Used when installing into a shared location
# such as /shareddata/{opt,modules} so other users can load the modules and
# read the install. Adds o+rX/g+rX only (never write); honors ${SUDO}.
#
# Args: one or more paths (files or dirs). Missing paths are skipped quietly.
# ----------------------------------------------------------------------------
make_world_readable() {
   local _sudo="${SUDO-sudo}"
   local _p
   for _p in "$@"; do
      [ -e "${_p}" ] || continue
      echo "[world-readable] chmod -R g+rX,o+rX ${_p}"
      ${_sudo} chmod -R g+rX,o+rX "${_p}" 2>/dev/null || true
   done
}

# make_group_rw -- set a shared-group ownership + permission model on the given
# paths (the nightlies rolling test tree). Owner root, group $1 (first arg),
# remaining args are the paths. The group gets read/write; "other" gets nothing;
# directories are made setgid so files created later inherit the group.
#
# We deliberately use the capital-X idiom (`g+rwX`) rather than a fixed numeric
# mode: a literal `chmod 0660` on files would strip the execute bit from the
# ROCm binaries (rocminfo, hipcc, amdclang, ...) and break the install. `g+rwX`
# adds group execute only where a file is a directory or ALREADY executable, so
# the net modes come out as: directories 2770 (setgid), non-executable data
# files 0660, and executables/scripts 0770 -- honouring "group rw, no other"
# while keeping the tree runnable.
make_group_rw() {
   local _sudo="${SUDO-sudo}"
   local _grp="$1"; shift
   local _p
   for _p in "$@"; do
      [ -e "${_p}" ] || continue
      echo "[group-rw] chown -R root:${_grp} + chmod g+rwX,o-rwx (+setgid dirs) ${_p}"
      ${_sudo} chown -R "root:${_grp}" "${_p}" 2>/dev/null || true
      ${_sudo} chmod -R o-rwx,g+rwX "${_p}" 2>/dev/null || true
      # Setgid on directories so files added later inherit the nightlies group.
      ${_sudo} find "${_p}" -type d -exec chmod g+s {} + 2>/dev/null || true
   done
}

# ----------------------------------------------------------------------------
# build_and_emit_mpich_wrappers -- build a from-source MPICH (ch4:ofi over
# libfabric) with the AMD LLVM compiler (amdclang/amdclang++/amdflang) taken
# from a local ROCm install, and emit its modulefile into the rocmplus tree so
# PrgEnv-amd-new/<pe>-<rocm> can auto-load it.
#
# Why this exists: amdflang (amdflang-new) cannot read cray-mpich's
# classic-Flang "V34" mpi.mod, so PrgEnv-amd-new layers this from-source build
# (compiled WITH amdflang) on top of the Cray PE to supply an amdflang-format
# mpi.mod plus matching mpicc/mpicxx/mpif90 wrappers. The PrgEnv-amd-new
# modulefile probes <plus_dir>/mpich-wrappers and loads whatever single build is
# present (its version token is the numeric ROCm version, not the PrgEnv tag),
# so the module name written here must live in that tree.
#
# The build uses the AMD compiler drivers + libfabric by ABSOLUTE PATH (no
# `module load`), so it is safe to call from the non-interactive install scripts
# and does NOT need cray-mpich loaded (this IS the replacement MPI).
#
# This function now keeps only the Cray/PrgEnv-amd-new build POLICY (when to
# build, MPI family, compiler/libfabric discovery + the install/module
# locations PrgEnv-amd-new probes) and delegates the actual download / build /
# install / modulefile emission to the single source of truth
# rocm/scripts/mpich_wrappers_setup.sh (--amd-install mode).
#
# Positional args:
#   $1 plus_dir        rocmplus module tree dir; modulefile is written to
#                      <plus_dir>/mpich-wrappers/<token>
#   $2 token           module version token (use the numeric ROCm version)
#   $3 amd_install     local ROCm/AMD-LLVM install root (has bin/amdclang,
#                      bin/amdclang++, bin/amdflang -- or llvm/bin/*)
#   $4 install_prefix  where to install the built MPICH (e.g. <amd_install>/mpich-wrappers)
#   $5 leaf_name       basename of the caller (provenance comment)
#   $6 leaf_commit     short git sha of the caller
#   $7 leaf_dirty      "clean" / "dirty" / "unknown"
#
# On a Cray, the wrappers are built whenever the env uses MPICH (the default;
# an OpenMPI PrgEnv already ships an amdflang-compatible mpi.mod and is skipped
# via MPI_FAMILY). The build is NOT conditioned on an amdflang version match
# anymore: cray-mpich's classic-Flang "V34" mpi.mod is unreadable by
# amdflang-new regardless of version, so PrgEnv-amd-new always needs this
# from-source wrapper. The old version probe is opt-in via FORTRAN_MATCHES_CRAY
# (see below).
#
# Env knobs (all optional):
#   BUILD_MPICH_WRAPPERS  1=build+emit (default); 0=skip entirely (no-op return)
#   MPI_FAMILY            mpich (default) builds; openmpi (or any non-mpich
#                         value) skips -- OpenMPI-based PrgEnvs need no wrapper.
#   FORTRAN_MATCHES_CRAY  0 (default) = always build on Cray (skip the version
#                         probe); 1=force skip (treat as matching cray-mpich);
#                         auto=compare the local amdflang version to the
#                         Cray-supplied amdflang and skip iff equal (legacy
#                         behavior; on an inconclusive probe we BUILD).
#   MPICH_VERSION         MPICH source version to fetch+build (default 4.3.0)
#   LIBFABRIC_PATH        --with-libfabric prefix; default: highest
#                         /opt/cray/libfabric/* (else error-skip)
#   REPLACE_EXISTING      1=rebuild even if install_prefix/bin/mpicc already exists
#
# This function is non-fatal by design: any "cannot build here" condition
# (missing compiler/libfabric/wget, or a failed build) logs a WARNING and
# returns 0, because PrgEnv-amd-new probes for the wrapper's presence and simply
# skips it when absent. Callers run under `set -e`, so we never let a build
# failure abort the surrounding ROCm install.
# ----------------------------------------------------------------------------

# _mw_flang_version PATH -- echo a comparable MAJOR.MINOR from `PATH --version`
# (the flang/clang version that governs .mod-format compatibility). Empty if the
# binary is missing or the output cannot be parsed.
_mw_flang_version() {
   local _p="$1"
   [ -n "${_p}" ] && [ -x "${_p}" ] || return 0
   "${_p}" --version 2>&1 \
      | grep -oiE 'version[[:space:]]+[0-9]+\.[0-9]+' \
      | head -n1 | grep -oE '[0-9]+\.[0-9]+'
}

# _mw_cray_amdflang -- echo the path to the Cray-supplied amdflang (the stock
# `amd` compiler module's), or empty if it cannot be located. Tries the env var
# the stock amd module exports, then parses `module show amd`.
_mw_cray_amdflang() {
   if [ -n "${CRAY_AMD_COMPILER_PREFIX:-}" ] && [ -x "${CRAY_AMD_COMPILER_PREFIX}/bin/amdflang" ]; then
      echo "${CRAY_AMD_COMPILER_PREFIX}/bin/amdflang"; return 0
   fi
   local _prefix=""
   if command -v module >/dev/null 2>&1; then
      _prefix="$(module show amd 2>&1 \
                 | sed -n 's#.*CRAY_AMD_COMPILER_PREFIX[[:space:]][[:space:]]*\([^[:space:]]*\).*#\1#p' \
                 | head -n1)"
   fi
   if [ -n "${_prefix}" ] && [ -x "${_prefix}/bin/amdflang" ]; then
      echo "${_prefix}/bin/amdflang"; return 0
   fi
   return 0
}

build_and_emit_mpich_wrappers() {
   local _plus_dir="$1"
   local _token="$2"
   local _amd_install="$3"
   local _install_prefix="$4"
   local _leaf_name="$5"
   local _leaf_commit="$6"
   local _leaf_dirty="$7"

   if [[ -z "${_plus_dir}" || -z "${_token}" || -z "${_amd_install}" || -z "${_install_prefix}" ]]; then
      echo "ERROR: build_and_emit_mpich_wrappers: args 1-4 are required" >&2
      return 2
   fi

   if [ "${BUILD_MPICH_WRAPPERS:-1}" = "0" ]; then
      echo "[mpich-wrappers] BUILD_MPICH_WRAPPERS=0 -> skipping build + modulefile"
      return 0
   fi

   # Exception 1: OpenMPI-based PrgEnv (MPI_FAMILY != mpich) needs no wrapper --
   # OpenMPI already ships an amdflang-compatible mpi.mod.
   local _mpi_family; _mpi_family="$(echo "${MPI_FAMILY:-mpich}" | tr '[:upper:]' '[:lower:]')"
   case "${_mpi_family}" in
      mpich|cray-mpich|"") : ;;
      *)
         echo "[mpich-wrappers] MPI_FAMILY='${_mpi_family}' (not mpich) -> no wrapper needed, skipping."
         return 0 ;;
   esac

   local _sudo="${SUDO-sudo}"
   _chown_root() { [ -z "${_sudo}" ] && return 0; ${_sudo} chown "$@"; }
   local _prov="${_leaf_name:-unknown}@${_leaf_commit:-unknown} (${_leaf_dirty:-unknown})"
   local _mpich_ver="${MPICH_VERSION:-4.3.0}"
   local _modfile="${_plus_dir}/mpich-wrappers/${_token}"

   # Locate the AMD LLVM compiler drivers (prefer <root>/bin, fall back to
   # <root>/llvm/bin -- some trees ship amdflang only under llvm/bin).
   local _cc="" _cxx="" _fc="" _d
   for _d in "${_amd_install}/bin" "${_amd_install}/llvm/bin"; do
      [ -z "${_cc}"  ] && [ -x "${_d}/amdclang"   ] && _cc="${_d}/amdclang"
      [ -z "${_cxx}" ] && [ -x "${_d}/amdclang++" ] && _cxx="${_d}/amdclang++"
      [ -z "${_fc}"  ] && [ -x "${_d}/amdflang"   ] && _fc="${_d}/amdflang"
   done
   if [[ -z "${_cc}" || -z "${_cxx}" || -z "${_fc}" ]]; then
      echo "WARNING: [mpich-wrappers] amdclang/amdclang++/amdflang not all found under" >&2
      echo "         ${_amd_install}/{bin,llvm/bin}; skipping wrapper build." >&2
      return 0
   fi

   # Exception 2 (OPT-IN ONLY): historically we skipped the build when the local
   # amdflang version string matched the Cray-supplied amdflang, on the theory
   # that cray-mpich's mpi.mod would then be readable. That theory is unsafe:
   # cray-mpich ships a classic-Flang "V34" mpi.mod that amdflang-new (LLVM
   # Flang) cannot read AT ALL, and the .mod ABI fingerprint can differ even
   # between same-numbered amdflang builds -- so a version "match" does NOT mean
   # cray-mpich's mpi.mod is usable. PrgEnv-amd-new therefore always needs this
   # from-source amdflang-format wrapper on Cray. The default is now to BUILD;
   # the version probe runs only when an operator explicitly sets
   # FORTRAN_MATCHES_CRAY=auto, and FORTRAN_MATCHES_CRAY=1 still force-skips.
   case "${FORTRAN_MATCHES_CRAY:-0}" in
      1)
         echo "[mpich-wrappers] FORTRAN_MATCHES_CRAY=1 -> Fortran matches Cray, skipping."
         return 0 ;;
      0)
         echo "[mpich-wrappers] FORTRAN_MATCHES_CRAY=0 (default) -> always building on Cray (skip version probe)." ;;
      *)
         local _loc_ver _cray_fc _cray_ver
         _loc_ver="$(_mw_flang_version "${_fc}")"
         _cray_fc="$(_mw_cray_amdflang)"
         _cray_ver="$(_mw_flang_version "${_cray_fc}")"
         if [[ -n "${_loc_ver}" && -n "${_cray_ver}" && "${_loc_ver}" = "${_cray_ver}" ]]; then
            echo "[mpich-wrappers] local amdflang ${_loc_ver} == Cray-supplied amdflang ${_cray_ver}"
            echo "                (${_cray_fc}): Fortran matches the Cray system -> skipping."
            return 0
         fi
         echo "[mpich-wrappers] Fortran version probe: local='${_loc_ver:-?}' cray='${_cray_ver:-?}'" \
              "-> building (differ or undeterminable)." ;;
   esac

   # Locate libfabric for --with-libfabric (ch4:ofi).
   local _libfab="${LIBFABRIC_PATH:-}"
   if [ -z "${_libfab}" ]; then
      _libfab="$(ls -1d /opt/cray/libfabric/*/ 2>/dev/null | sort -V | tail -n1)"
      _libfab="${_libfab%/}"
   fi
   if [[ -z "${_libfab}" || ! -d "${_libfab}" ]]; then
      echo "WARNING: [mpich-wrappers] no libfabric found (set LIBFABRIC_PATH);" >&2
      echo "         skipping wrapper build." >&2
      return 0
   fi

   # Skip if already built AND the modulefile is present (idempotent re-runs).
   if [[ -x "${_install_prefix}/bin/mpicc" && -f "${_modfile}" && "${REPLACE_EXISTING:-0}" != "1" ]]; then
      echo "[mpich-wrappers] ${_install_prefix}/bin/mpicc + ${_modfile} already present;"
      echo "                skipping (pass REPLACE_EXISTING=1 to rebuild)."
      return 0
   fi

   # --------------- delegate the build to the relocated leaf --------------
   # The actual MPICH build + modulefile emission lives in the single source
   # of truth rocm/scripts/mpich_wrappers_setup.sh (--amd-install mode:
   # module-free, amdclang/amdclang++/amdflang from the rocm install). This
   # function keeps only the Cray/PrgEnv-amd-new policy (when to build, MPI
   # family, libfabric/compiler discovery) and the on-disk locations the
   # PrgEnv-amd-new modulefile probes:
   #   install -> ${_install_prefix}      (under the rocm-<ver> SDK tree)
   #   module  -> ${_plus_dir}/mpich-wrappers/${_token}
   # Failure is non-fatal: PrgEnv-amd-new probes for the wrapper and simply
   # skips it when absent.
   local _leaf_script
   _leaf_script="$(cd "$(dirname "${BASH_SOURCE[0]}")/../rocm/scripts" 2>/dev/null && pwd -P)/mpich_wrappers_setup.sh"
   if [ ! -x "${_leaf_script}" ]; then
      echo "WARNING: [mpich-wrappers] leaf script not found/executable at ${_leaf_script};" >&2
      echo "         skipping wrapper build." >&2
      return 0
   fi

   echo "=================================================="
   echo " [mpich-wrappers] delegating to ${_leaf_script}"
   echo "   amd-install = ${_amd_install}"
   echo "   libfabric   = ${_libfab}"
   echo "   install to  = ${_install_prefix}"
   echo "   modulefile  = ${_modfile}"
   echo "=================================================="

   local -a _leaf_args=(
      --build-mpich-wrappers 1
      --rocm-version            "${_token}"
      --amd-install             "${_amd_install}"
      --install-path-no-version "${_install_prefix}"
      --module-path             "$(dirname "${_modfile}")"
      --mpich-version           "${_mpich_ver}"
      --libfabric-path          "${_libfab}"
   )
   [ "${REPLACE_EXISTING:-0}" = "1" ] && _leaf_args+=( --replace 1 )

   local _rc=0
   "${_leaf_script}" "${_leaf_args[@]}" || _rc=$?
   # 0 = built; 43 = NOOP_RC (already present / opt-out) -> both success.
   if [ "${_rc}" -ne 0 ] && [ "${_rc}" -ne 43 ]; then
      echo "WARNING: [mpich-wrappers] leaf build failed (rc=${_rc});" >&2
      echo "         PrgEnv-amd-new will simply skip the absent wrapper." >&2
      return 0
   fi
   echo "  + ${_modfile}"
}
