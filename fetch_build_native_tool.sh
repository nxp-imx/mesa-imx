#!/bin/bash
#==============================================================================
# Native Tools Build Script for Mesa Cross-Compilation
#==============================================================================
#
# Purpose: Fetch and build all native tools required for Mesa cross-compilation:
#   - LLVM (native)
#   - SPIRV-LLVM-Translator
#   - SPIRV-Tools
#   - libclc
#   - Mesa native tools (mesa_clc, vtn_bindgen2, panfrost_compile, bifrost_compiler)
#
# After running this script, run ./build_mesa_cross.sh to cross-compile Mesa.
#
# The script is organized into independent "components":
#   llvm, spirv-translator, spirv-tools, libclc, mesa
# and two "phases":
#   fetch  -> clone/update sources
#   build  -> configure + compile + install
#
# Typical workflows:
#   # First time (default): fetch everything and build everything
#   ./fetch_build_native_tool.sh --sdk-target-sysroot /opt/fsl-imx-.../sysroots/armv8...
#
#   # If edited source, rebuild without fetching (incremental):
#   ./fetch_build_native_tool.sh --sdk-target-sysroot /opt/fsl-imx-.../sysroots/armv8... --no-fetch
#
#   # Only fetch sources, do not build:
#   ./fetch_build_native_tool.sh --sdk-target-sysroot /opt/fsl-imx-.../sysroots/armv8... --no-build
#
#   # Only rebuild LLVM and the mesa native tools (no fetch):
#   ./fetch_build_native_tool.sh --sdk-target-sysroot /opt/fsl-imx-.../sysroots/armv8... --no-fetch --comp llvm,mesa
#
#   # Wipe libclc build dir first, then rebuild only libclc:
#   ./fetch_build_native_tool.sh --sdk-target-sysroot /opt/fsl-imx-.../sysroots/armv8... --no-fetch --clean --comp libclc
#
#==============================================================================


set -e

#==============================================================================
# Paths and configuration
#==============================================================================

# Target sysroot used by llvm-config-target wrapper (required, set via --sdk-target-sysroot).
SDK_TARGET_SYSROOT=""

# Script directory (mesa-imx root)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

NATIVE_ROOT_DIR="${SCRIPT_DIR}/build_native"

CLC_INSTALL_DIR="${SCRIPT_DIR}/install/usr/share/clc"

# Parallel jobs
JOBS="${JOBS:-$(nproc)}"

# LLVM GitHub repository
LLVM_REPO="https://github.com/llvm/llvm-project.git"

# SPIRV-LLVM-Translator repository
SPIRV_TRANSLATOR_REPO="https://github.com/KhronosGroup/SPIRV-LLVM-Translator.git"

#==============================================================================
# Component / phase control (defaults)
#==============================================================================

# Known components, in build order.
ALL_COMPONENTS="llvm spirv-translator spirv-tools libclc mesa"

# Empty SELECTED_COMPONENTS means "all components".
SELECTED_COMPONENTS=""

# Phase toggles. By default both phases run; --no-fetch / --no-build skip one.
DO_FETCH=1
DO_BUILD=1

# Remove the build directory of each selected component before building it.
DO_CLEAN=0

#==============================================================================
# Command line parsing
#==============================================================================

show_help() {
    cat <<EOF
Usage: ./fetch_build_native_tool.sh [OPTIONS]

Build host-side LLVM and Mesa native tools for Mesa cross-compilation.

Supported components (default: all, processed in this build order):
  llvm               Native LLVM + clang
  spirv-translator   SPIRV-LLVM-Translator
  spirv-tools        SPIRV-Tools (+ SPIRV-Headers)
  libclc             libclc (built from the LLVM checkout)
  mesa               Mesa native tools (mesa_clc, vtn_bindgen2, panfrost_compile, bifrost_compiler)

Component selection:
  --comp LIST                 Comma/space separated subset of components to act on
                              (e.g. --comp llvm,mesa). Default: all.

Phase control (default: run both fetch and build):
  --no-fetch                  Skip the fetch phase; build on the existing checkout
  --no-build                  Skip the build phase (only fetch sources)

Build modifiers:
  --clean                     Remove the build directory of each selected
                              component before building (then build fresh).
                              Without --clean, builds are incremental.

Required (only for llvm, spirv-translator, libclc):
  --sdk-target-sysroot PATH   Target sysroot used to auto-detect the LLVM
                              version. Not needed for a mesa-only build
                              (--comp mesa), which uses the already-installed
                              host LLVM under build_native/native_tool/llvm.
                              e.g. /opt/fsl-imx-.../sysroots/armv8-2a-poky-linux

Other:
  --native-path PATH          Native workspace root holding the llvm/mesa
                              sources, build caches and installed tools
                              (default: build_native). Can live anywhere,
                              e.g. /opt/aaa. Layout underneath:
                              <path>/llvm_native, <path>/mesa_native,
                              <path>/native_tool/{llvm,mesa}.
  --jobs N                    Number of parallel build jobs (default: nproc)
  --help, -h                  Show this help message

Notes:
  * Without --clean, the build phase is incremental (ninja only recompiles
    changed sources), so editing LLVM source and re-running --no-fetch is fast.
EOF

    exit 0
}

# Normalize a comma/space separated component list and validate entries.
set_selected_components() {
    local raw="$1"
    local normalized=""
    raw="${raw//,/ }"
    local c known
    for c in ${raw}; do
        known=0
        local k
        for k in ${ALL_COMPONENTS}; do
            [[ "${k}" == "${c}" ]] && known=1
        done
        if [[ ${known} -eq 0 ]]; then
            echo "ERROR: Unknown component '${c}'."
            echo "Valid components: ${ALL_COMPONENTS}"
            exit 1
        fi
        normalized="${normalized} ${c}"
    done
    SELECTED_COMPONENTS="${normalized# }"
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --sdk-target-sysroot)
            SDK_TARGET_SYSROOT="$2"
            shift 2
            ;;
        --jobs)
            JOBS="$2"
            shift 2
            ;;
        --native-path)
            NATIVE_ROOT_DIR="$2"
            shift 2
            ;;
        --comp)
            set_selected_components "$2"
            shift 2
            ;;
        --no-fetch)
            DO_FETCH=0
            shift
            ;;
        --no-build)
            DO_BUILD=0
            shift
            ;;
        --clean)
            DO_CLEAN=1
            shift
            ;;
        --help|-h)
            show_help
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage information."
            exit 1
            ;;
    esac
done

# Returns 0 if the given component should be acted on.

component_selected() {
    local c="$1"
    if [[ -z "${SELECTED_COMPONENTS}" ]]; then
        return 0
    fi
    local s
    for s in ${SELECTED_COMPONENTS}; do
        [[ "${s}" == "${c}" ]] && return 0
    done
    return 1
}

# Remove a component's build directory (used by --clean before building).
clean_build_dir() {
    local c="$1"
    case "${c}" in
        llvm)
            echo "Clean: removing LLVM build dir ${LLVM_BUILD_DIR}"
            rm -rf "${LLVM_BUILD_DIR}"
            ;;
        spirv-translator)
            echo "Clean: removing SPIRV-LLVM-Translator build dir ${SPIRV_TRANSLATOR_BUILD}"
            rm -rf "${SPIRV_TRANSLATOR_BUILD}"
            ;;
        spirv-tools)
            echo "Clean: removing SPIRV-Tools build dir ${SPIRV_TOOLS_BUILD}"
            rm -rf "${SPIRV_TOOLS_BUILD}"
            ;;
        libclc)
            echo "Clean: removing libclc build dir ${LIBCLC_BUILD}"
            rm -rf "${LIBCLC_BUILD}"
            ;;
        mesa)
            echo "Clean: removing Mesa native build dir ${MESA_NATIVE_BUILD_DIR}"
            rm -rf "${MESA_NATIVE_BUILD_DIR}"
            ;;
    esac
}

if [[ "${NATIVE_ROOT_DIR}" != /* ]]; then
    NATIVE_ROOT_DIR="${SCRIPT_DIR}/${NATIVE_ROOT_DIR}"
fi
NATIVE_ROOT_DIR="${NATIVE_ROOT_DIR%/}"

NATIVE_OUTPUT_DIR="${NATIVE_ROOT_DIR}/native_tool"

LLVM_WORK_DIR="${NATIVE_ROOT_DIR}/llvm_native"
LLVM_SRC_DIR="${LLVM_WORK_DIR}/src"
LLVM_BUILD_DIR="${LLVM_WORK_DIR}/build"
LLVM_REPO_DIR="${LLVM_SRC_DIR}/llvm-project"
SPIRV_TRANSLATOR_SRC="${LLVM_SRC_DIR}/SPIRV-LLVM-Translator"
SPIRV_TRANSLATOR_BUILD="${LLVM_WORK_DIR}/build_spirv_translator"
LIBCLC_BUILD="${LLVM_WORK_DIR}/build_libclc"
SPIRV_TOOLS_SRC="${LLVM_SRC_DIR}/SPIRV-Tools"
SPIRV_TOOLS_BUILD="${LLVM_WORK_DIR}/build_spirv_tools"
SPIRV_HEADERS_SRC="${LLVM_SRC_DIR}/SPIRV-Headers"

MESA_NATIVE_ROOT="${NATIVE_ROOT_DIR}/mesa_native"
MESA_NATIVE_BUILD_DIR="${MESA_NATIVE_ROOT}/build"

INSTALL_PREFIX="${NATIVE_OUTPUT_DIR}/llvm"
MESA_NATIVE_INSTALL_DIR="${NATIVE_OUTPUT_DIR}/mesa"

#==============================================================================
# Validate required arguments
#==============================================================================

NEED_SYSROOT=0
if component_selected llvm || component_selected spirv-translator || component_selected libclc; then
    NEED_SYSROOT=1
fi

if [[ ${NEED_SYSROOT} -eq 1 && -z "${SDK_TARGET_SYSROOT}" ]]; then
    echo "ERROR: --sdk-target-sysroot is required when building llvm,"
    echo "       spirv-translator or libclc."
    echo "Use --help for usage information."
    exit 1
fi

#==============================================================================
# Auto-detect LLVM version from SDK target sysroot
#==============================================================================

LLVM_VERSION=""
LLVM_MAJOR=""
LLVM_TAG=""
SPIRV_TRANSLATOR_BRANCH=""

if [[ ${NEED_SYSROOT} -eq 1 ]]; then
    LLVM_CONFIG_DIR="${SDK_TARGET_SYSROOT}/usr/include/llvm/Config"
    if [[ ! -d "${LLVM_CONFIG_DIR}" ]]; then
        echo "ERROR: Cannot find directory ${LLVM_CONFIG_DIR}"
        echo "Ensure SDK_TARGET_SYSROOT is correct and LLVM headers are installed."
        exit 1
    fi

    LLVM_VERSION="$(grep -rh '#define LLVM_VERSION_STRING' "${LLVM_CONFIG_DIR}/" 2>/dev/null | head -1 | sed 's/.*"\(.*\)".*/\1/')"
    if [[ -z "${LLVM_VERSION}" ]]; then
        echo "ERROR: Failed to find LLVM_VERSION_STRING in any file under ${LLVM_CONFIG_DIR}/"
        exit 1
    fi

    LLVM_MAJOR="${LLVM_VERSION%%.*}"
    LLVM_TAG="llvmorg-${LLVM_VERSION}"
    SPIRV_TRANSLATOR_BRANCH="llvm_release_${LLVM_MAJOR}0"

    echo "Auto-detected LLVM version: ${LLVM_VERSION} (major: ${LLVM_MAJOR})"
else
    echo "No sysroot-dependent component selected; skipping LLVM version detection."
fi

echo "${LLVM_VERSION:+LLVM ${LLVM_VERSION} + SPIRV-LLVM-Translator }Native Build Script"
echo "=========================================="
echo "SDK_TARGET_SYSROOT:     ${SDK_TARGET_SYSROOT}"
echo "LLVM_SRC_DIR:           ${LLVM_SRC_DIR}"
echo "LLVM_BUILD_DIR:         ${LLVM_BUILD_DIR}"
echo "SPIRV_TRANSLATOR_SRC:   ${SPIRV_TRANSLATOR_SRC}"
echo "INSTALL_PREFIX:         ${INSTALL_PREFIX}"
echo "MESA_NATIVE_BUILD_DIR:  ${MESA_NATIVE_BUILD_DIR}"
echo "MESA_NATIVE_INSTALL_DIR:${MESA_NATIVE_INSTALL_DIR}"
echo "LLVM_TAG:               ${LLVM_TAG}"
echo "SPIRV_TRANSLATOR_BRANCH: ${SPIRV_TRANSLATOR_BRANCH}"
echo "JOBS:                   ${JOBS}"
echo "------------------------------------------"
echo "Components:             ${SELECTED_COMPONENTS:-all (${ALL_COMPONENTS})}"
echo "Fetch phase:            $([[ ${DO_FETCH} -eq 1 ]] && echo on || echo off)"
echo "Build phase:            $([[ ${DO_BUILD} -eq 1 ]] && echo on || echo off)"
echo "Clean before build:     $([[ ${DO_CLEAN} -eq 1 ]] && echo yes || echo no)"
echo "=========================================="

#==============================================================================
# Step 1: Fetch sources
#==============================================================================

fetch_llvm() {
    echo "========================================"
    echo "Fetch: LLVM ${LLVM_VERSION} source"
    echo "========================================"
    if [[ -d "${LLVM_REPO_DIR}/.git" ]]; then
        echo "LLVM source directory exists, skipping clone"
    else
        echo "Cloning LLVM repository..."
        mkdir -p "${LLVM_SRC_DIR}"
        git clone --depth 1 --branch "${LLVM_TAG}" "${LLVM_REPO}" "${LLVM_REPO_DIR}"
    fi
}

fetch_spirv_translator() {
    echo "========================================"
    echo "Fetch: SPIRV-LLVM-Translator source"
    echo "========================================"
    if [[ -d "${SPIRV_TRANSLATOR_SRC}/.git" ]]; then
        echo "SPIRV-LLVM-Translator source exists, updating..."
        cd "${SPIRV_TRANSLATOR_SRC}"
        git fetch origin
        git checkout "${SPIRV_TRANSLATOR_BRANCH}" || git checkout -b "${SPIRV_TRANSLATOR_BRANCH}" "origin/${SPIRV_TRANSLATOR_BRANCH}"
        git pull origin "${SPIRV_TRANSLATOR_BRANCH}" || true
    else
        echo "Cloning SPIRV-LLVM-Translator repository..."
        git clone --depth 1 --branch "${SPIRV_TRANSLATOR_BRANCH}" "${SPIRV_TRANSLATOR_REPO}" "${SPIRV_TRANSLATOR_SRC}"
    fi
}

fetch_spirv_tools() {
    echo "========================================"
    echo "Fetch: SPIRV-Tools and SPIRV-Headers source"
    echo "========================================"
    if [[ -d "${SPIRV_HEADERS_SRC}/.git" ]]; then
        echo "SPIRV-Headers source exists, skipping clone"
    else
        echo "Cloning SPIRV-Headers repository..."
        git clone --depth 1 https://github.com/KhronosGroup/SPIRV-Headers.git "${SPIRV_HEADERS_SRC}"
    fi

    if [[ -d "${SPIRV_TOOLS_SRC}/.git" ]]; then
        echo "SPIRV-Tools source exists, skipping clone"
    else
        echo "Cloning SPIRV-Tools repository..."
        git clone --depth 1 https://github.com/KhronosGroup/SPIRV-Tools.git "${SPIRV_TOOLS_SRC}"
    fi
}

if [[ ${DO_FETCH} -eq 1 ]]; then
    component_selected llvm             && fetch_llvm
    component_selected spirv-translator && fetch_spirv_translator
    component_selected spirv-tools      && fetch_spirv_tools
    # libclc ships inside the LLVM checkout; mesa lives in this repo.
else
    echo "Fetch phase disabled; using existing sources."
fi

if [[ ${DO_BUILD} -ne 1 ]]; then
    echo ""
    echo "Build phase disabled; nothing more to do."
    exit 0
fi

#==============================================================================
# Step 2: Configure and build LLVM
#==============================================================================

build_llvm() (
    echo "========================================"
    echo "Build: LLVM"
    echo "========================================"

    [[ ${DO_CLEAN} -eq 1 ]] && clean_build_dir llvm

    mkdir -p "${LLVM_BUILD_DIR}"
    cd "${LLVM_BUILD_DIR}"

    # Track whether cmake ran so we know whether to re-install.
    local _cmake_ran=0
    if [[ ! -f "${LLVM_BUILD_DIR}/build.ninja" ]]; then
        echo "Configuring LLVM CMake..."

        cmake -G Ninja "${LLVM_REPO_DIR}/llvm" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
            -DLLVM_ENABLE_PROJECTS="clang" \
            -DLLVM_ENABLE_RUNTIMES="" \
            -DLLVM_TARGETS_TO_BUILD="X86;SPIRV" \
            -DLLVM_BUILD_TOOLS=ON \
            -DLLVM_BUILD_UTILS=ON \
            -DLLVM_INCLUDE_TESTS=OFF \
            -DLLVM_INCLUDE_EXAMPLES=OFF \
            -DLLVM_INCLUDE_DOCS=OFF \
            -DLLVM_INCLUDE_BENCHMARKS=OFF \
            -DLLVM_ENABLE_BINDINGS=OFF \
            -DLLVM_ENABLE_OCAMLDOC=OFF \
            -DLLVM_ENABLE_Z3_SOLVER=OFF \
            -DLLVM_ENABLE_ZLIB=ON \
            -DLLVM_ENABLE_ZSTD=OFF \
            -DLLVM_ENABLE_RTTI=ON \
            -DLLVM_LINK_LLVM_DYLIB=ON \
            -DCLANG_LINK_CLANG_DYLIB=ON \
            -DCLANG_BUILD_TOOLS=ON
        _cmake_ran=1
    else
        echo "LLVM already configured, skipping cmake"
    fi

    # ninja is incremental: this recompiles only changed sources after edits.
    echo "Building LLVM (this may take a long time on first build)..."
    ninja -j"${JOBS}"

    # Skip ninja install when cmake was not re-run and clang is already installed,
    # since walking LLVM's full install manifest is slow (~thousands of files).
    if [[ ${_cmake_ran} -eq 1 ]] || [[ ! -x "${INSTALL_PREFIX}/bin/clang" ]]; then
        echo "Installing LLVM..."
        ninja install
    else
        echo "LLVM already installed and up-to-date, skipping ninja install"
    fi
)

#==============================================================================
# Step 3: Configure and build SPIRV-LLVM-Translator
#==============================================================================

build_spirv_translator() (
    echo "========================================"
    echo "Build: SPIRV-LLVM-Translator"
    echo "========================================"

    # Dependency check: SPIRV-LLVM-Translator requires an installed LLVM.
    if [[ ! -x "${INSTALL_PREFIX}/bin/clang" ]]; then
        echo "ERROR: SPIRV-LLVM-Translator requires LLVM to be built first."
        echo "       Run: $0 --comp llvm,spirv-translator  (or build llvm first)"
        exit 1
    fi

    [[ ${DO_CLEAN} -eq 1 ]] && clean_build_dir spirv-translator

    mkdir -p "${SPIRV_TRANSLATOR_BUILD}"
    cd "${SPIRV_TRANSLATOR_BUILD}"

    if [[ ! -f "${SPIRV_TRANSLATOR_BUILD}/build.ninja" ]]; then
        echo "Configuring SPIRV-LLVM-Translator CMake..."

        cmake -G Ninja "${SPIRV_TRANSLATOR_SRC}" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
            -DLLVM_DIR="${INSTALL_PREFIX}/lib/cmake/llvm" \
            -DLLVM_EXTERNAL_LIT="${LLVM_BUILD_DIR}/bin/llvm-lit" \
            -DBUILD_SHARED_LIBS=ON \
            -DLLVM_SPIRV_INCLUDE_TESTS=OFF
    else
        echo "SPIRV-LLVM-Translator already configured, skipping cmake"
    fi

    echo "Building SPIRV-LLVM-Translator..."
    ninja -j"${JOBS}"

    echo "Installing SPIRV-LLVM-Translator..."
    ninja install
)

#==============================================================================
# Step 4: Configure and build SPIRV-Tools
#==============================================================================

build_spirv_tools() (
    echo "========================================"
    echo "Build: SPIRV-Tools"
    echo "========================================"

    [[ ${DO_CLEAN} -eq 1 ]] && clean_build_dir spirv-tools

    mkdir -p "${SPIRV_TOOLS_BUILD}"
    cd "${SPIRV_TOOLS_BUILD}"

    if [[ ! -f "${SPIRV_TOOLS_BUILD}/build.ninja" ]]; then
        echo "Configuring SPIRV-Tools CMake..."

        cmake -G Ninja "${SPIRV_TOOLS_SRC}" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
            -DSPIRV-Headers_SOURCE_DIR="${SPIRV_HEADERS_SRC}" \
            -DSPIRV_SKIP_TESTS=ON \
            -DBUILD_SHARED_LIBS=ON
    else
        echo "SPIRV-Tools already configured, skipping cmake"
    fi

    echo "Building SPIRV-Tools..."
    ninja -j"${JOBS}"

    echo "Installing SPIRV-Tools..."
    ninja install
)

#==============================================================================
# Step 5: Configure and build libclc
#==============================================================================

build_libclc() (
    echo "========================================"
    echo "Build: libclc"
    echo "========================================"

    # Dependency check: libclc requires an installed LLVM/clang.
    if [[ ! -x "${INSTALL_PREFIX}/bin/clang" ]]; then
        echo "ERROR: libclc requires LLVM (clang) to be built first."
        echo "       Run: $0 --comp llvm,libclc  (or build llvm first)"
        exit 1
    fi

    [[ ${DO_CLEAN} -eq 1 ]] && clean_build_dir libclc

    mkdir -p "${LIBCLC_BUILD}"
    cd "${LIBCLC_BUILD}"

    if [[ ! -f "${LIBCLC_BUILD}/build.ninja" ]]; then
        echo "Configuring libclc CMake..."

        cmake -G Ninja "${LLVM_REPO_DIR}/libclc" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
            -DCMAKE_C_COMPILER="${INSTALL_PREFIX}/bin/clang" \
            -DCMAKE_CXX_COMPILER="${INSTALL_PREFIX}/bin/clang++" \
            -DLLVM_DIR="${INSTALL_PREFIX}/lib/cmake/llvm" \
            -DLIBCLC_TARGETS_TO_BUILD="spirv-mesa3d-;spirv64-mesa3d-;"
    else
        echo "libclc already configured, skipping cmake"
    fi

    echo "Building libclc..."
    export LD_LIBRARY_PATH="${INSTALL_PREFIX}/lib:${LD_LIBRARY_PATH:-}"
    ninja -j"${JOBS}"

    echo "Installing libclc..."
    ninja install

    # Stage the libclc SPIR-V outputs into the cross-build install tree so the
    # OpenCL runtime can find them under /usr/share/clc on the target.
    echo "Installing libclc SPIR-V into ${CLC_INSTALL_DIR}"
    mkdir -p "${CLC_INSTALL_DIR}"
    local spv copied=0
    for spv in spirv-mesa3d-.spv spirv64-mesa3d-.spv; do
        if [[ -f "${LIBCLC_BUILD}/${spv}" ]]; then
            cp "${LIBCLC_BUILD}/${spv}" "${CLC_INSTALL_DIR}/${spv}"
            copied=1
        fi
    done
    if [[ ${copied} -eq 1 ]]; then
        echo "Installed libclc SPIR-V to ${CLC_INSTALL_DIR}"
    else
        echo "WARNING: no libclc .spv files found in ${LIBCLC_BUILD}"
    fi
)


#==============================================================================
# Step 6 + 7: llvm-config wrapper and pkg-config files
#==============================================================================

generate_llvm_config_wrapper() {
    echo "========================================"
    echo "Finalize: llvm-config wrapper for cross-compilation"
    echo "========================================"

    local LLVM_VER="${LLVM_VERSION}"
    local LLVM_PREFIX="${SDK_TARGET_SYSROOT}/usr"
    local LLVM_CONFIG_WRAPPER="${INSTALL_PREFIX}/bin/llvm-config-target"

    mkdir -p "${INSTALL_PREFIX}/bin"
    cat > "${LLVM_CONFIG_WRAPPER}" << WRAPPER_EOF
#!/bin/bash
# llvm-config wrapper for cross-compilation
# Target LLVM is aarch64 binary, cannot run on x86_64
case "\$1" in
    --version) echo "${LLVM_VER}" ;;
    --prefix) echo "${LLVM_PREFIX}" ;;
    --bindir) echo "${LLVM_PREFIX}/bin" ;;
    --includedir) echo "${LLVM_PREFIX}/include" ;;
    --libdir) echo "${LLVM_PREFIX}/lib" ;;
    --cppflags) echo "-I${LLVM_PREFIX}/include -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS" ;;
    --cflags) echo "-I${LLVM_PREFIX}/include -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS" ;;
    --cxxflags) echo "-I${LLVM_PREFIX}/include -std=c++17 -fno-exceptions -funwind-tables -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS" ;;
    --ldflags) echo "-L${LLVM_PREFIX}/lib" ;;
    --system-libs) echo "-lrt -ldl -lpthread -lm -lz" ;;
    --libs) echo "-L${LLVM_PREFIX}/lib -lLLVM" ;;
    --link-static) ;;
    --shared-mode) echo "shared" ;;
    --targets-built) echo "AArch64 ARM AMDGPU SPIRV" ;;
    --components) echo "aarch64 aarch64asmparser aarch64codegen aarch64desc aarch64disassembler aarch64info aarch64utils aggressiveinstcombine all all-targets amdgpu amdgpuasmparser amdgpucodegen amdgpudesc amdgpudisassembler amdgpuinfo amdgputargetmca amdgpuutils analysis arm armasmparser armcodegen armdesc armdisassembler arminfo armutils asmparser asmprinter binaryformat bitreader bitstreamreader bitwriter cfguard cgdata codegen codegentypes core coroutines coverage debuginfocodeview debuginfodwarf debuginfogsym debuginfologicalview debuginfomsf debuginfopdb demangle diff dlltooldriver dwarflinker dwarflinkerclassic dwarflinkerparallel dwp engine executionengine extensions filecheck frontendatomic frontenddirective frontenddriver frontendhlsl frontendoffloading frontendopenacc frontentopenmp fuzzercli fuzzmutate globalisel hipstdpar instcombine instrumentation interfacestub interpreter ipo irreader jitlink libdriver lineeditor linker lto mc mca mcdisassembler mcjit mcparser mirparser native nativecodegen objcarcopts objcopy object objectyaml option orcdebugging orcjit orcshared orctargetprocess passes profiledata remarks runtimedyld scalaropts selectiondag spirv spirvanalysis spirvcodegen spirvdesc spirvinfo support symbolize tablegen target targetparser textapi textapibinaryreader transformutils vectorize windowsdriver windowsmanifest" ;;
    --has-rtti) echo "YES" ;;
    --link-shared) ;;
    *) echo "Unknown option: \$1" >&2; exit 1 ;;
esac
WRAPPER_EOF
    chmod +x "${LLVM_CONFIG_WRAPPER}"
    echo "Generated llvm-config wrapper: ${LLVM_CONFIG_WRAPPER}"
}

generate_pkgconfig_files() {
    echo "========================================"
    echo "Finalize: pkg-config files"
    echo "========================================"

    mkdir -p "${INSTALL_PREFIX}/lib/pkgconfig"
    cat > "${INSTALL_PREFIX}/lib/pkgconfig/LLVMSPIRVLib.pc" << EOF
prefix=${INSTALL_PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: LLVMSPIRVLib
Description: LLVM/SPIR-V bi-directional translator
Version: ${LLVM_MAJOR}.1.0.0
URL: https://github.com/KhronosGroup/SPIRV-LLVM-Translator

Libs: -L\${libdir} -lLLVMSPIRVLib
Cflags: -I\${includedir}
EOF

    cat > "${INSTALL_PREFIX}/lib/pkgconfig/libclc.pc" << EOF
prefix=${INSTALL_PREFIX}
exec_prefix=\${prefix}
libexecdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libclc
Description: Library requirements of the OpenCL C programming language
Version: ${LLVM_MAJOR}.1.0
URL: https://libclc.llvm.org/

Libs:
Cflags:
EOF
}

#==============================================================================
# Step 8: Build Mesa native tools (mesa_clc, vtn_bindgen2, panfrost_compile, bifrost_compiler)
#==============================================================================

build_mesa_native() {
    echo "========================================"
    echo "Build: Mesa native tools"
    echo "========================================"

    local LLVM_NATIVE_PATH="${INSTALL_PREFIX}"

    [[ ${DO_CLEAN} -eq 1 ]] && clean_build_dir mesa

    # A meson build directory records the source tree it was configured from, so
    # a native workspace shared between several checkouts (e.g. git worktrees)
    # would silently keep rebuilding the source tree it was first configured
    # with. That is exactly the panfrost_compile ABI mismatch we want to avoid,
    # so re-point the build dir at this checkout whenever it differs.
    #
    # This runs before the llvm-config wrapper below is written, because
    # discarding an unusable build dir also discards that wrapper.
    local configured_src=""
    if [[ -f "${MESA_NATIVE_BUILD_DIR}/meson-info/meson-info.json" ]]; then
        configured_src="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["directories"]["source"])' \
            "${MESA_NATIVE_BUILD_DIR}/meson-info/meson-info.json" 2>/dev/null || true)"
    fi

    local setup_args=()
    local do_setup=1
    if [[ "${configured_src}" == "${SCRIPT_DIR}" ]]; then
        do_setup=0
        echo "Native tools already configured for ${SCRIPT_DIR}, skipping meson setup"
    elif [[ -n "${configured_src}" ]]; then
        setup_args=(--reconfigure)
        echo "Native tool build dir was configured for a different source tree:"
        echo "  old: ${configured_src}"
        echo "  new: ${SCRIPT_DIR}"
        echo "Reconfiguring (this rebuilds the native tools from scratch)..."
    elif [[ -d "${MESA_NATIVE_BUILD_DIR}" ]]; then
        # Build dir exists but has no usable meson metadata (interrupted
        # configure). Discard it and configure from scratch.
        echo "Native tool build dir has no usable meson metadata; reconfiguring from scratch..."
        rm -rf "${MESA_NATIVE_BUILD_DIR}"
    else
        echo "Configuring native tools..."
    fi

    mkdir -p "${MESA_NATIVE_BUILD_DIR}" "${MESA_NATIVE_INSTALL_DIR}/bin"

    # Create llvm-config wrapper that handles shared-only LLVM builds
    # The real llvm-config returns build paths instead of install paths, so we fix that here
    local LLVM_CONFIG_WRAPPER="${MESA_NATIVE_BUILD_DIR}/llvm-config"
    local LLVM_PREFIX="${LLVM_NATIVE_PATH}"
    local LLVM_LIBDIR="${LLVM_NATIVE_PATH}/lib"
    local LLVM_INCLUDEDIR="${LLVM_NATIVE_PATH}/include"
    local LLVM_BINDIR="${LLVM_NATIVE_PATH}/bin"
    local LLVM_VER
    LLVM_VER="$(${LLVM_NATIVE_PATH}/bin/llvm-config --version)"
    cat > "${LLVM_CONFIG_WRAPPER}" << LLVMCFG_EOF
#!/bin/bash
# llvm-config wrapper for shared-only LLVM builds
# Fixes paths and handles --libs with shared library

PREFIX="${LLVM_PREFIX}"
LIBDIR="${LLVM_LIBDIR}"
INCLUDEDIR="${LLVM_INCLUDEDIR}"
BINDIR="${LLVM_BINDIR}"
VERSION="${LLVM_VER}"

case "\$1" in
    --version) echo "\$VERSION"; exit 0 ;;
    --prefix) echo "\$PREFIX"; exit 0 ;;
    --bindir) echo "\$BINDIR"; exit 0 ;;
    --includedir) echo "\$INCLUDEDIR"; exit 0 ;;
    --libdir) echo "\$LIBDIR"; exit 0 ;;
    --shared-mode) echo "shared"; exit 0 ;;
    --link-shared) exit 0 ;;
    --cppflags) echo "-I\$INCLUDEDIR -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS"; exit 0 ;;
    --cflags) echo "-I\$INCLUDEDIR -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS"; exit 0 ;;
    --cxxflags) echo "-I\$INCLUDEDIR -std=c++17 -fno-exceptions -funwind-tables -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS"; exit 0 ;;
    --ldflags) echo "-L\$LIBDIR"; exit 0 ;;
    --system-libs) echo "-lrt -ldl -lpthread -lm -lz"; exit 0 ;;
    --libs) echo "-lLLVM"; exit 0 ;;
    --has-rtti) echo "YES"; exit 0 ;;
esac

# For other queries, use the real llvm-config but fix paths in output
OUTPUT="\$(${LLVM_NATIVE_PATH}/bin/llvm-config "\$@" 2>&1)"
RET=\$?
echo "\$OUTPUT" | sed "s|${LLVM_NATIVE_PATH%/install}/[^/]*/lib|\$LIBDIR|g"
exit \$RET
LLVMCFG_EOF
    chmod +x "${LLVM_CONFIG_WRAPPER}"

    # Setup native build environment
    export LLVM_CONFIG="${LLVM_CONFIG_WRAPPER}"
    export PATH="${MESA_NATIVE_BUILD_DIR}:${LLVM_NATIVE_PATH}/bin:${PATH}"
    export LD_LIBRARY_PATH="${LLVM_NATIVE_PATH}/lib:${LD_LIBRARY_PATH:-}"
    export PKG_CONFIG_PATH="${LLVM_NATIVE_PATH}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export CMAKE_PREFIX_PATH="${LLVM_NATIVE_PATH}/lib/cmake:${CMAKE_PREFIX_PATH:-}"
    export LIBRARY_PATH="${LLVM_NATIVE_PATH}/lib:${LIBRARY_PATH:-}"

    # Unset cross-compilation variables
    unset CC CXX CPP LD AR NM STRIP PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR

    echo "LLVM_CONFIG: ${LLVM_CONFIG}"
    echo "LLVM Version: $(${LLVM_CONFIG} --version 2>/dev/null || echo 'not found')"

    if [[ ${do_setup} -eq 1 ]]; then
        cd "${SCRIPT_DIR}"
        meson setup "${setup_args[@]}" "${MESA_NATIVE_BUILD_DIR}" \
            -Dprefix="${MESA_NATIVE_INSTALL_DIR}" \
            -Dmesa-clc=enabled \
            -Dinstall-mesa-clc=true \
            -Dgallium-drivers=panfrost \
            -Dvulkan-drivers= \
            -Dtools=panfrost \
            -Dglx=disabled \
            -Degl=disabled \
            -Dgles1=disabled \
            -Dgles2=disabled \
            -Dopengl=false \
            -Dplatforms= \
            -Dllvm=enabled \
            -Dshared-llvm=enabled \
            -Dprecomp-compiler=auto \
            -Dbuild-tests=false
    fi

    echo "Building native tools (mesa_clc, vtn_bindgen2, panfrost_compile, bifrost_compiler)..."
    ninja -C "${MESA_NATIVE_BUILD_DIR}" -j"${JOBS}" src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 src/panfrost/clc/panfrost_compile src/panfrost/bifrost_compiler

    cp "${MESA_NATIVE_BUILD_DIR}/src/compiler/clc/mesa_clc" \
       "${MESA_NATIVE_INSTALL_DIR}/bin/mesa_clc"
    cp "${MESA_NATIVE_BUILD_DIR}/src/compiler/spirv/vtn_bindgen2" \
       "${MESA_NATIVE_INSTALL_DIR}/bin/vtn_bindgen2"
    cp "${MESA_NATIVE_BUILD_DIR}/src/panfrost/clc/panfrost_compile" \
       "${MESA_NATIVE_INSTALL_DIR}/bin/panfrost_compile"
    cp "${MESA_NATIVE_BUILD_DIR}/src/panfrost/bifrost_compiler" \
       "${MESA_NATIVE_INSTALL_DIR}/bin/bifrost_compiler"
}

#==============================================================================
# Run selected build steps
#==============================================================================

component_selected llvm             && build_llvm
component_selected spirv-translator && build_spirv_translator
component_selected spirv-tools      && build_spirv_tools
component_selected libclc           && build_libclc

# Regenerate the cross-compilation helpers whenever any LLVM-stack component
# was (re)built, since they describe the just-installed prefix.
if component_selected llvm || component_selected spirv-translator || component_selected libclc; then
    generate_llvm_config_wrapper
    generate_pkgconfig_files
fi

component_selected mesa             && build_mesa_native

#==============================================================================
# Done
#==============================================================================

echo ""
echo "=========================================="
echo "Native tools build complete!"
echo "=========================================="
echo ""
echo "LLVM install directory: ${INSTALL_PREFIX}"
echo "Mesa native build directory: ${MESA_NATIVE_BUILD_DIR}"
echo "Portable native tool output: ${NATIVE_OUTPUT_DIR}"
echo ""
echo "Now run:"
echo "  ./build_mesa_cross.sh --sdk-env ENV_FILE"
