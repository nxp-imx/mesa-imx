#!/bin/bash
#==============================================================================
# Mesa Cross-Compilation Script for i.MX (Panfrost/PanVK + Rusticl)
#==============================================================================
#
# Purpose: Cross-compile Mesa with Panfrost (Valhall G310) + PanVK + Rusticl
#
# Prerequisites:
#   1. Run ./fetch_build_native_tool.sh to build LLVM and native Mesa tools
#   2. Install rust(if needed):
#      $ curl --proto '=https' --tlsv1.2 https://sh.rustup.rs -sSf | sh
#      $ source ~/.cargo/env
#   3. Ensure Rust toolchain >= 1.78 and add AArch64 target:
#      $ rustup target add aarch64-unknown-linux-gnu
#   4. Install bindgen-cli:
#      $ cargo install bindgen-cli

#
# Usage:
#   ./build_mesa_cross.sh [OPTIONS]
#
# Options:
#   --debug     Build with debug symbols and no optimization
#   --asan      Enable AddressSanitizer (requires libasan on target)
#   --tsan      Enable ThreadSanitizer (requires libtsan on target)
#   --clean     Clean build directory before building
#   --help      Show this help message
#
# Note: ASAN and TSAN are mutually exclusive.
#       For sanitizers to work, target rootfs must have corresponding
#       runtime libraries (libasan.so / libtsan.so).
#
#==============================================================================

set -e

#==============================================================================
# Parse command line arguments
#==============================================================================

BUILD_TYPE="release"
ENABLE_ASAN=0
ENABLE_TSAN=0
CLEAN_BUILD=0
BUILD_TESTS=0
NATIVE_TOOL_PATH=""
SDK_ENV_SCRIPT=""

show_help() {
    cat <<EOF
Usage:
  ./build_mesa_cross.sh --sdk-env <PATH> [OPTIONS]

Options:
  --sdk-env PATH          Path to SDK environment-setup script (required)
                          e.g. /opt/fsl-imx-.../environment-setup-armv8a-poky-linux
  --debug                 Build with debug symbols and no optimization
  --asan                  Enable AddressSanitizer (requires libasan on target)
  --tsan                  Enable ThreadSanitizer (requires libtsan on target)
  --clean                 Clean build directory before building
  --build-tests           Build all unit tests (disabled by default) and
                          collect the test binaries into install/opt/mesa-tests
                          so they can be deployed and run on the target board
  --native-path PATH      Native workspace root (default: build_native). Holds
                          llvm/mesa sources, build caches and installed tools
                          under <path>/native_tool/{llvm,mesa}. Refreshed in
                          sync with the source tree before each cross build.
  --help, -h              Show this help message
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --sdk-env)
            SDK_ENV_SCRIPT="$2"
            shift 2
            ;;
        --debug)
            BUILD_TYPE="debug"
            shift
            ;;
        --asan)
            ENABLE_ASAN=1
            shift
            ;;
        --tsan)
            ENABLE_TSAN=1
            shift
            ;;
        --clean)
            CLEAN_BUILD=1
            shift
            ;;
        --build-tests)
            BUILD_TESTS=1
            shift
            ;;
        --native-path)
            NATIVE_TOOL_PATH="$2"
            shift 2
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

# Validate options
if [[ ${ENABLE_ASAN} -eq 1 && ${ENABLE_TSAN} -eq 1 ]]; then
    echo "ERROR: ASAN and TSAN are mutually exclusive. Choose one."
    exit 1
fi

if [[ -z "${SDK_ENV_SCRIPT}" ]]; then
    echo "ERROR: --sdk-env is required."
    echo "Use --help for usage information."
    exit 1
fi

if [[ ! -f "${SDK_ENV_SCRIPT}" ]]; then
    echo "ERROR: SDK environment script not found: ${SDK_ENV_SCRIPT}"
    exit 1
fi

#==============================================================================
# Configuration
#==============================================================================
SDK_PATH="$(dirname "${SDK_ENV_SCRIPT}")"

MESA_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${NATIVE_TOOL_PATH}" ]]; then
    NATIVE_TOOL_PATH="${MESA_SRC}/build_native"
elif [[ "${NATIVE_TOOL_PATH}" != /* ]]; then
    NATIVE_TOOL_PATH="${MESA_SRC}/${NATIVE_TOOL_PATH}"
fi

if [[ -d "${NATIVE_TOOL_PATH}" ]]; then
    NATIVE_TOOL_PATH="$(cd "${NATIVE_TOOL_PATH}" && pwd -P)"
fi

BUILD_DIR="${MESA_SRC}/build"
# llvm-config stand-in describing the *target* LLVM, generated per build from
# the SDK sysroot by generate_target_llvm_config(). Deliberately not named
# plain "llvm-config": BUILD_DIR goes on PATH, where that would shadow the
# native llvm-config.
TARGET_LLVM_CONFIG="${BUILD_DIR}/llvm-config-target"
# Install prefix on target system (not local path)
# Libraries will be installed to DESTDIR + PREFIX
INSTALL_PREFIX="/usr"
DESTDIR="${MESA_SRC}/install"
JOBS="${JOBS:-$(nproc)}"
CROSS_FILE="${MESA_SRC}/aarch64-poky-linux.cross"
HOST_PKG_CONFIG="/usr/bin/pkg-config"

NATIVE_OUTPUT_DIR="${NATIVE_TOOL_PATH}/native_tool"
LLVM_NATIVE_PATH="${NATIVE_OUTPUT_DIR}/llvm"
MESA_NATIVE_BIN_DIRS="${NATIVE_OUTPUT_DIR}/mesa/bin"

if [[ ! -x "${LLVM_NATIVE_PATH}/bin/llvm-config" ]]; then
    echo "ERROR: Native LLVM not found under ${NATIVE_TOOL_PATH}"
    echo "Expected layout:"
    echo "  ${NATIVE_OUTPUT_DIR}/llvm/bin/llvm-config"
    echo ""
    echo "Run ./fetch_build_native_tool.sh first to build native tools."
    exit 1
fi

# Clean build if requested
if [[ ${CLEAN_BUILD} -eq 1 ]]; then
    echo "Cleaning build directory..."
    rm -rf "${BUILD_DIR}" "${DESTDIR}" "${CROSS_FILE}"
fi

# Determine sanitizer string for display
SANITIZER_STR="none"
[[ ${ENABLE_ASAN} -eq 1 ]] && SANITIZER_STR="asan"
[[ ${ENABLE_TSAN} -eq 1 ]] && SANITIZER_STR="tsan"

echo "Mesa Cross-Compilation Script"
echo "=========================================="
echo "SDK_PATH:         ${SDK_PATH}"
echo "NATIVE_TOOL_PATH: ${NATIVE_TOOL_PATH}"
echo "LLVM_NATIVE_PATH: ${LLVM_NATIVE_PATH}"
echo "BUILD_DIR:        ${BUILD_DIR}"
echo "INSTALL_PREFIX:   ${INSTALL_PREFIX}"
echo "DESTDIR:          ${DESTDIR}"
echo "BUILD_TYPE:       ${BUILD_TYPE}"
echo "SANITIZER:        ${SANITIZER_STR}"
echo "BUILD_TESTS:      ${BUILD_TESTS}"
echo "JOBS:             ${JOBS}"
echo "=========================================="


#==============================================================================
# Step 1: Cross-compile Mesa
#==============================================================================

build_cross_mesa() {
    echo "========================================"
    echo "Step 2: Cross-compiling Mesa"
    echo "========================================"

    refresh_native_tools

    setup_cross_env

    # build-tests value from the --build-tests switch
    local BUILD_TESTS_OPT="false"
    if [[ ${BUILD_TESTS} -eq 1 ]]; then
        BUILD_TESTS_OPT="true"
    fi

    if [[ ! -f "${BUILD_DIR}/build.ninja" ]]; then
        echo "Configuring cross-compilation..."
        
        # Build type options
        local BUILDTYPE_OPTS=""
        if [[ "${BUILD_TYPE}" == "debug" ]]; then
            BUILDTYPE_OPTS="--buildtype=debug -Db_ndebug=false"
        else
            BUILDTYPE_OPTS="--buildtype=release -Db_ndebug=true"
        fi
        
        # Note: Sanitizer flags are added via cross file [built-in options] section
        # instead of -Db_sanitize, because Meson's sanitizer linker test fails
        # in cross-compilation mode.
        meson setup "${BUILD_DIR}" \
            --cross-file "${CROSS_FILE}" \
            --prefix="${INSTALL_PREFIX}" \
            ${BUILDTYPE_OPTS} \
            -Dgallium-drivers=panfrost \
            -Dvulkan-drivers=panfrost \
            -Dpanfrost-rust=true \
            -Dgallium-rusticl=true \
            -Dplatforms=wayland,x11 \
            -Degl=enabled \
            -Dgles1=enabled \
            -Dgles2=enabled \
            -Dglx=auto \
            -Dopengl=true \
            -Dllvm=enabled \
            -Dshared-llvm=enabled \
            -Ddraw-use-llvm=true \
            -Dmesa-clc=system \
            -Dprecomp-compiler=system \
            -Dbuild-tests=${BUILD_TESTS_OPT} \
            -Dgallium-va=disabled \
            -Dgbm=enabled \
            -Dglvnd=disabled \
            -Dglx-read-only-text=true \
            -Dlibunwind=disabled \
            -Dlmsensors=disabled \
            -Dvideo-codecs=all \
            -Dxmlconfig=enabled \
            -Dinstall-mesa-clc=true \
            -Dmesa-clc-bundle-headers=enabled
    else
        # Build dir already configured: make sure the build-tests state matches
        # the current --build-tests switch (incremental, no clean needed).
        echo "Reusing existing build dir; syncing build-tests=${BUILD_TESTS_OPT}"
        meson configure "${BUILD_DIR}" -Dbuild-tests=${BUILD_TESTS_OPT}
    fi

    echo "Building Mesa..."
    ninja -C "${BUILD_DIR}" -j"${JOBS}"

    echo "Mesa cross-compilation complete"
}



#==============================================================================
# Setup cross-compilation environment
#==============================================================================

refresh_native_tools() {
    echo "========================================"
    echo "Refreshing Mesa native tools (keeps panfrost_compile in sync with source)"
    echo "========================================"
    "${MESA_SRC}/fetch_build_native_tool.sh" \
        --native-path "${NATIVE_TOOL_PATH}" \
        --no-fetch \
        --comp mesa \
        --jobs "${JOBS}"
}

#==============================================================================
# llvm-config for the *target* LLVM
#==============================================================================
#
# Mesa's meson build queries llvm-config for include/lib paths that end up
# verbatim on the cross compile and link command lines. The target LLVM is an
# aarch64 build, so its own llvm-config cannot run on an x86_64 host and we have
# to emulate it.
#
# This wrapper is a description of the *target*, not an artifact of the native
# tools, so it is generated here from ${SDKTARGETSYSROOT} - the very sysroot the
# cross compiler is invoked with. Deriving both from one source makes it
# structurally impossible for the LLVM paths to point at a different rootfs than
# the one --sysroot selects. (Getting that wrong used to produce confusing
# failures such as a stray -L leaking a foreign /usr/lib/libm.so linker script
# into the link, or worse, silently mixing headers and libLLVM.so from two
# unrelated rootfs.)
generate_target_llvm_config() {
    local LLVM_PREFIX="${SDKTARGETSYSROOT}/usr"
    local LLVM_CONFIG_DIR="${LLVM_PREFIX}/include/llvm/Config"

    if [[ ! -d "${LLVM_CONFIG_DIR}" ]]; then
        echo "ERROR: No target LLVM headers under ${LLVM_CONFIG_DIR}"
        echo "Mesa is configured with -Dllvm=enabled, so the SDK sysroot must"
        echo "provide LLVM development files."
        exit 1
    fi

    local TARGET_LLVM_VERSION
    TARGET_LLVM_VERSION="$(grep -rh '#define LLVM_VERSION_STRING' \
        "${LLVM_CONFIG_DIR}/" 2>/dev/null | head -1 | sed 's/.*"\(.*\)".*/\1/')"
    if [[ -z "${TARGET_LLVM_VERSION}" ]]; then
        echo "ERROR: Failed to read LLVM_VERSION_STRING from ${LLVM_CONFIG_DIR}/"
        exit 1
    fi

    # The native tools (mesa_clc, panfrost_compile) link the host libLLVM and
    # feed their output to a driver built against the target libLLVM, so the two
    # LLVM versions have to match. This is the one real constraint tying the
    # native workspace to the SDK; check it instead of hoping the user passed the
    # same sysroot to both scripts.
    local NATIVE_LLVM_VERSION
    NATIVE_LLVM_VERSION="$("${LLVM_NATIVE_PATH}/bin/llvm-config" --version 2>/dev/null || true)"
    if [[ -z "${NATIVE_LLVM_VERSION}" ]]; then
        echo "ERROR: Cannot run ${LLVM_NATIVE_PATH}/bin/llvm-config"
        echo "The native LLVM install looks broken. Rebuild it with:"
        echo "  ./fetch_build_native_tool.sh --sdk-target-sysroot ${SDKTARGETSYSROOT} --native-path ${NATIVE_TOOL_PATH} --comp llvm"
        exit 1
    fi

    if [[ "${NATIVE_LLVM_VERSION}" != "${TARGET_LLVM_VERSION}" ]]; then
        echo "ERROR: LLVM version mismatch between native tools and SDK sysroot"
        echo "  native (${LLVM_NATIVE_PATH}): ${NATIVE_LLVM_VERSION}"
        echo "  target (${SDKTARGETSYSROOT}): ${TARGET_LLVM_VERSION}"
        echo ""
        echo "Rebuild the native LLVM stack against this SDK:"
        echo "  ./fetch_build_native_tool.sh --sdk-target-sysroot ${SDKTARGETSYSROOT} --native-path ${NATIVE_TOOL_PATH}"
        exit 1
    fi

    echo "Target LLVM: ${TARGET_LLVM_VERSION} (${LLVM_PREFIX})"

    mkdir -p "${BUILD_DIR}"
    cat > "${TARGET_LLVM_CONFIG}" << WRAPPER_EOF
#!/bin/bash
# llvm-config for the target (aarch64) LLVM.
# Auto-generated by build_mesa_cross.sh - do not edit.
# The real llvm-config is an aarch64 binary and cannot run on an x86_64 host,
# so every answer below is derived from the cross build's own sysroot.
case "\$1" in
    --version) echo "${TARGET_LLVM_VERSION}" ;;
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
    chmod +x "${TARGET_LLVM_CONFIG}"
    echo "Generated target llvm-config: ${TARGET_LLVM_CONFIG}"
}

setup_cross_env() {
    echo "Setting up cross-compilation environment..."

    # Source the SDK environment script
    # Note: SDK script checks LD_LIBRARY_PATH and returns 1 if set, so unset it temporarily
    local SAVED_LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
    unset LD_LIBRARY_PATH
    source "${SDK_ENV_SCRIPT}"
    if [[ -n "${SAVED_LD_LIBRARY_PATH}" ]]; then
        export LD_LIBRARY_PATH="${SAVED_LD_LIBRARY_PATH}"
    fi

    # SDK sets CC/CXX with full flags including -march, -fstack-protector-strong, --sysroot, etc.
    # Keep these as-is - the cross file will use them

    # Add native tools and LLVM to PATH
    export PATH="${MESA_NATIVE_BIN_DIRS}:${LLVM_NATIVE_PATH}/bin:${PATH}"

    # Native tools need LD_LIBRARY_PATH to find libLLVM.so
    export LD_LIBRARY_PATH="${LLVM_NATIVE_PATH}/lib:${LD_LIBRARY_PATH:-}"

    # SDK uses PKG_CONFIG_PATH, but we need PKG_CONFIG_LIBDIR for cross-compilation
    # to prevent finding host packages
    export PKG_CONFIG_LIBDIR="${SDKTARGETSYSROOT}/usr/lib/pkgconfig:${SDKTARGETSYSROOT}/usr/share/pkgconfig"
    export PKG_CONFIG_PATH=""

    # Prefer the SDK-provided pkg-config wrapper (sets
    # PKG_CONFIG_FDO_SYSROOT_RULES=1 so pkgconf does not prefix --variable
    # results with the sysroot). This makes libclc's libexecdir resolve to the
    # on-target path (e.g. /usr/share/clc) regardless of which pkg-config the
    # build host has installed. Fall back to the host pkg-config if absent.
    if [[ -x "${OECORE_NATIVE_SYSROOT}/usr/bin/pkg-config" ]]; then
        HOST_PKG_CONFIG="${OECORE_NATIVE_SYSROOT}/usr/bin/pkg-config"
    fi

    # Rust cross-compilation - generate .cargo/config.toml
    mkdir -p "${MESA_SRC}/.cargo"
    cat > "${MESA_SRC}/.cargo/config.toml" << CARGO_EOF
[target.aarch64-unknown-linux-gnu]
linker = "aarch64-poky-linux-gcc"
rustflags = ["-C", "link-arg=--sysroot=${SDKTARGETSYSROOT}"]
CARGO_EOF
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_RUSTFLAGS="-C link-arg=--sysroot=${SDKTARGETSYSROOT}"

    # bindgen configuration
    # -O2: avoid _FORTIFY_SOURCE warning (requires optimization)
    # -U_FORTIFY_SOURCE: undefine _FORTIFY_SOURCE from sysroot headers
    # Get GCC version dynamically from compiler
    local GCC_VERSION
    GCC_VERSION="$(aarch64-poky-linux-gcc -dumpversion)"
    local CXX_INCLUDE="${SDKTARGETSYSROOT}/usr/include/c++/${GCC_VERSION}"
    local CXX_INCLUDE_ARCH="${SDKTARGETSYSROOT}/usr/include/c++/${GCC_VERSION}/aarch64-poky-linux"
    export BINDGEN_EXTRA_CLANG_ARGS="--target=aarch64-linux-gnu --sysroot=${SDKTARGETSYSROOT} -I${SDKTARGETSYSROOT}/usr/include -I${CXX_INCLUDE} -I${CXX_INCLUDE_ARCH} -O2 -U_FORTIFY_SOURCE"

    # Create dummy rustfmt to avoid bindgen warnings (rustfmt is optional for formatting)
    mkdir -p "${BUILD_DIR}"
    cat > "${BUILD_DIR}/rustfmt" << 'RUSTFMT_EOF'
#!/bin/bash
# Dummy rustfmt - just pass through stdin to stdout
cat
RUSTFMT_EOF
    chmod +x "${BUILD_DIR}/rustfmt"
    export PATH="${BUILD_DIR}:${PATH}"

    # Generate cross file from SDK environment
    # All compiler flags (-march, --sysroot, etc.) come from SDK's CC/CXX
    if [[ ! -x "${HOST_PKG_CONFIG}" ]]; then
        echo "ERROR: Host pkg-config not executable: ${HOST_PKG_CONFIG}"
        exit 1
    fi

    # Describe the target LLVM from this build's own sysroot (and verify the
    # native LLVM matches it) before the cross file points meson at the result.
    generate_target_llvm_config

    echo "Generating cross file: ${CROSS_FILE}"
    
    # Convert CC/CXX strings to meson array format
    # e.g., "gcc -O2 -Wall" -> ['gcc', '-O2', '-Wall']
    # First normalize multiple spaces to single space, then convert to array
    local CC_ARRAY CXX_ARRAY
    CC_ARRAY="['$(echo ${CC} | sed 's/  */ /g' | sed "s/ /', '/g")']" 
    CXX_ARRAY="['$(echo ${CXX} | sed 's/  */ /g' | sed "s/ /', '/g")']"

    # Sanitizer flags - added directly to cross file instead of Meson's b_sanitize
    # because b_sanitize's linker test can fail in cross-compilation
    local SANITIZER_CFLAGS=""
    local SANITIZER_LDFLAGS=""
    if [[ ${ENABLE_ASAN} -eq 1 ]]; then
        SANITIZER_CFLAGS="'-fsanitize=address', '-fno-omit-frame-pointer'"
        SANITIZER_LDFLAGS="'-fsanitize=address'"
    elif [[ ${ENABLE_TSAN} -eq 1 ]]; then
        SANITIZER_CFLAGS="'-fsanitize=thread'"
        SANITIZER_LDFLAGS="'-fsanitize=thread'"
    fi

    # Build c_args/cpp_args/link_args sections
    local EXTRA_ARGS_SECTION=""
    if [[ -n "${SANITIZER_CFLAGS}" ]]; then
        EXTRA_ARGS_SECTION="
[built-in options]
c_args = [${SANITIZER_CFLAGS}]
cpp_args = [${SANITIZER_CFLAGS}]
c_link_args = [${SANITIZER_LDFLAGS}]
cpp_link_args = [${SANITIZER_LDFLAGS}]"
    fi
    
    cat > "${CROSS_FILE}" << CROSSFILE_EOF
# Meson cross file for aarch64-poky-linux (i.MX)
# Auto-generated by build_mesa_cross.sh from SDK environment
# SDK: ${SDK_PATH}
# Build type: ${BUILD_TYPE}, Sanitizer: ${SANITIZER_STR}

[binaries]
c = ${CC_ARRAY}
cpp = ${CXX_ARRAY}
ar = '${AR}'
nm = '${NM}'
strip = '${STRIP}'
readelf = '${READELF}'
objcopy = '${OBJCOPY}'
pkg-config = '${HOST_PKG_CONFIG}'
llvm-config = '${TARGET_LLVM_CONFIG}'
rust = ['rustc', '--target', 'aarch64-unknown-linux-gnu']
${EXTRA_ARGS_SECTION}

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
CROSSFILE_EOF

    echo "CC:     ${CC}"
    echo "CXX:    ${CXX}"
    echo "CFLAGS: ${CFLAGS}"
    echo "SDKTARGETSYSROOT: ${SDKTARGETSYSROOT}"
}

#==============================================================================
# Step 3: Install Mesa
#==============================================================================

install_mesa() {
    echo "========================================"
    echo "Step 3: Installing Mesa"
    echo "========================================"

    setup_cross_env

    # Install with DESTDIR so files go to local staging directory
    # but paths inside libraries use INSTALL_PREFIX (/usr)
    DESTDIR="${DESTDIR}" ninja -C "${BUILD_DIR}" install

    local STAGING="${DESTDIR}"/${INSTALL_PREFIX}

    # Create dri directory with driver symlinks
    local DRI_DIR="${STAGING}/lib/dri"
    mkdir -p "${DRI_DIR}"

    # Remove files not needed on target
    rm -rf "${DESTDIR}/etc"
    rm -rf "${DESTDIR}/opt"
    rm -rf "${DESTDIR}/install/lib"
    rm -rf "${STAGING}/include"
    rm -rf "${STAGING}/share"
    rm -rf "${STAGING}/lib/pkgconfig"

    echo "Mesa installed to: ${DESTDIR}"
    echo "Copy ${DESTDIR}/* to target rootfs"
}

#==============================================================================
# Step 4 (optional): Collect unit-test binaries for the target
#==============================================================================

# When --build-tests is set, gather every cross-built test executable into
# ${DESTDIR}/opt/mesa-tests so they get deployed with the rest of install/ and
# can be run directly on the board. Must run AFTER install_mesa(), which wipes
# ${DESTDIR}/opt.
COLLECTED_TESTS=()

collect_tests() {
    [[ ${BUILD_TESTS} -eq 1 ]] || return 0

    echo "========================================"
    echo "Step 4: Collecting unit-test binaries"
    echo "========================================"

    local TESTS_DIR="${DESTDIR}/opt/mesa-tests"
    mkdir -p "${TESTS_DIR}"

    # Ask meson for the list of registered tests and pull cmd[0] (the test
    # executable). Keep only real ELF binaries that live under BUILD_DIR, which
    # filters out host-run python wrappers (whose cmd[0] is python or a .py).
    local introspect_json
    introspect_json="$(meson introspect "${BUILD_DIR}" --tests 2>/dev/null)"
    if [[ $? -ne 0 || -z "${introspect_json}" ]]; then
        echo "WARNING: 'meson introspect --tests' failed or returned nothing;" \
             "no test binaries collected"
        return 0
    fi

    local test_bins
    test_bins="$(printf '%s' "${introspect_json}" | python3 -c '
import json, sys
data = json.load(sys.stdin)
for t in data:
    cmd = t.get("cmd") or []
    if cmd:
        print(cmd[0])
')"

    local bin
    while IFS= read -r bin; do
        [[ -n "${bin}" ]] || continue
        # Only files inside the build dir and recognized as ELF executables.
        case "${bin}" in
            "${BUILD_DIR}"/*) ;;
            *) continue ;;
        esac
        [[ -f "${bin}" ]] || continue
        if file -b "${bin}" 2>/dev/null | grep -q "ELF"; then
            cp -f "${bin}" "${TESTS_DIR}/"
            COLLECTED_TESTS+=("$(basename "${bin}")")
        fi
    done <<< "${test_bins}"

    echo "Collected ${#COLLECTED_TESTS[@]} test binaries into ${TESTS_DIR}"
}

#==============================================================================
# Main
#==============================================================================

main() {
    cd "${MESA_SRC}"

    build_cross_mesa
    install_mesa
    collect_tests

    echo ""
    echo "=========================================="
    echo "Mesa cross-compilation complete!"
    echo "=========================================="
    echo "Build output: ${BUILD_DIR}"
    echo "Staging directory: ${DESTDIR}${INSTALL_PREFIX}"
    echo ""
    echo "To deploy to target, copy:"
    echo "  ${DESTDIR}${INSTALL_PREFIX}/* -> /usr/"

    if [[ ${BUILD_TESTS} -eq 1 ]]; then
        echo ""
        echo "Unit tests were built and collected to:"
        echo "  ${DESTDIR}/opt/mesa-tests/"
        echo "They deploy with 'nfs-deploy install/* <NFS_DIR> -r' to /opt/mesa-tests"
        echo "on the board. Run a gtest binary there, e.g.:"
        echo "  /opt/mesa-tests/nir_tests --gtest_filter='*loop_unroll*'"
        if [[ ${#COLLECTED_TESTS[@]} -gt 0 ]]; then
            echo ""
            local unique_tests
            unique_tests="$(printf '%s\n' "${COLLECTED_TESTS[@]}" | sort -u)"
            echo "Collected test binaries ($(echo "${unique_tests}" | wc -l)):"
            echo "${unique_tests}" | sed 's/^/  /'
        fi
    fi
}

main
