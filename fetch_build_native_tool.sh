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
#   - Mesa native tools (mesa_clc, vtn_bindgen2, panfrost_compile)
#
# After running this script, run ./build_mesa_cross.sh to cross-compile Mesa.
#
#==============================================================================

set -e

#==============================================================================
# User Configuration - Modify these paths as needed
#==============================================================================

# SDK path for cross-compilation (used to generate llvm-config-target wrapper)
SDK_PATH="/opt/fsl-imx-internal-xwayland/6.18-whinlatter"

# LLVM version - should match the version in the SDK toolchain
LLVM_VERSION="21.1.3"
LLVM_MAJOR="${LLVM_VERSION%%.*}"

# Script directory (mesa-imx root)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Native workspace root under mesa-imx/build_native
NATIVE_ROOT_DIR="${SCRIPT_DIR}/build_native"

# LLVM source and build directories under mesa-imx/build_native/llvm_native
LLVM_BUILD_DIR="${NATIVE_ROOT_DIR}/llvm_native"
LLVM_SRC_DIR="${LLVM_BUILD_DIR}"
LLVM_REPO_DIR="${LLVM_SRC_DIR}/llvm-project"
SPIRV_TRANSLATOR_SRC="${LLVM_SRC_DIR}/SPIRV-LLVM-Translator"
SPIRV_TRANSLATOR_BUILD="${LLVM_SRC_DIR}/build_spirv_translator"

# libclc build directory
LIBCLC_BUILD="${LLVM_SRC_DIR}/build_libclc"

# SPIRV-Tools source and build directories
SPIRV_TOOLS_SRC="${LLVM_SRC_DIR}/SPIRV-Tools"
SPIRV_TOOLS_BUILD="${LLVM_SRC_DIR}/build_spirv_tools"
SPIRV_HEADERS_SRC="${LLVM_SRC_DIR}/SPIRV-Headers"

# Install directory (LLVM, libclc, SPIRV-LLVM-Translator, SPIRV-Tools installed together)
INSTALL_PREFIX="${LLVM_BUILD_DIR}/install"

# Parallel jobs
JOBS="${JOBS:-$(nproc)}"

# LLVM GitHub repository
LLVM_REPO="https://github.com/llvm/llvm-project.git"
LLVM_BRANCH="release/${LLVM_MAJOR}.x"

# SPIRV-LLVM-Translator repository
SPIRV_TRANSLATOR_REPO="https://github.com/KhronosGroup/SPIRV-LLVM-Translator.git"
SPIRV_TRANSLATOR_BRANCH="llvm_release_${LLVM_MAJOR}0"

echo "LLVM ${LLVM_VERSION} + SPIRV-LLVM-Translator Native Build Script"
echo "=========================================="
echo "LLVM_SRC_DIR:           ${LLVM_SRC_DIR}"
echo "LLVM_BUILD_DIR:         ${LLVM_BUILD_DIR}"
echo "SPIRV_TRANSLATOR_SRC:   ${SPIRV_TRANSLATOR_SRC}"
echo "INSTALL_PREFIX:         ${INSTALL_PREFIX}"
echo "LLVM_BRANCH:            ${LLVM_BRANCH}"
echo "SPIRV_TRANSLATOR_BRANCH: ${SPIRV_TRANSLATOR_BRANCH}"
echo "JOBS:                   ${JOBS}"
echo "=========================================="

#==============================================================================
# Step 1: Fetch sources
#==============================================================================

echo "========================================"
echo "Step 1a: Fetching LLVM ${LLVM_VERSION} source"
echo "========================================"

if [[ -d "${LLVM_REPO_DIR}/.git" ]]; then
    echo "LLVM source directory exists, skipping clone"
else
    echo "Cloning LLVM repository..."
    mkdir -p "${LLVM_SRC_DIR}"
    git clone --depth 1 --branch "${LLVM_BRANCH}" "${LLVM_REPO}" "${LLVM_REPO_DIR}"
fi

echo "========================================"
echo "Step 1b: Fetching SPIRV-LLVM-Translator source"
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

echo "========================================"
echo "Step 1c: Fetching SPIRV-Tools and SPIRV-Headers source"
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

#==============================================================================
# Step 2: Configure and build LLVM
#==============================================================================

echo "========================================"
echo "Step 2: Configuring and building LLVM"
echo "========================================"

mkdir -p "${LLVM_BUILD_DIR}"
cd "${LLVM_BUILD_DIR}"

if [[ ! -f "${LLVM_BUILD_DIR}/build.ninja" ]]; then
    echo "Configuring LLVM CMake..."
    
    cmake -G Ninja "${LLVM_REPO_DIR}/llvm" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
        -DLLVM_ENABLE_PROJECTS="clang" \
        -DLLVM_ENABLE_RUNTIMES="" \
        -DLLVM_TARGETS_TO_BUILD="X86;AArch64;AMDGPU;SPIRV" \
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
fi

if [[ ! -f "${LLVM_BUILD_DIR}/bin/llvm-config" ]]; then
    echo "Building LLVM (this may take a long time)..."
    ninja -j"${JOBS}"
else
    echo "LLVM already built, skipping"
fi

if [[ ! -f "${INSTALL_PREFIX}/bin/llvm-config" ]]; then
    echo "Installing LLVM..."
    ninja install
else
    echo "LLVM already installed, skipping"
fi

#==============================================================================
# Step 3: Configure and build SPIRV-LLVM-Translator
#==============================================================================

echo "========================================"
echo "Step 3: Configuring and building SPIRV-LLVM-Translator"
echo "========================================"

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
fi

echo "Building SPIRV-LLVM-Translator..."
ninja -j"${JOBS}"

echo "Installing SPIRV-LLVM-Translator..."
ninja install

#==============================================================================
# Step 4: Configure and build SPIRV-Tools
#==============================================================================

echo "========================================"
echo "Step 4: Configuring and building SPIRV-Tools"
echo "========================================"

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
fi

echo "Building SPIRV-Tools..."
ninja -j"${JOBS}"

echo "Installing SPIRV-Tools..."
ninja install

#==============================================================================
# Step 5: Configure and build libclc
#==============================================================================

echo "========================================"
echo "Step 5: Configuring and building libclc"
echo "========================================"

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
        -DLIBCLC_TARGETS_TO_BUILD="spirv-mesa3d-;spirv64-mesa3d-"
fi

echo "Building libclc..."
export LD_LIBRARY_PATH="${INSTALL_PREFIX}/lib:${LD_LIBRARY_PATH:-}"
ninja -j"${JOBS}"

echo "Installing libclc..."
ninja install

#==============================================================================
# Step 6: Generate llvm-config wrapper for cross-compilation
#==============================================================================

echo "========================================"
echo "Step 6: Generating llvm-config wrapper for cross-compilation"
echo "========================================"

generate_llvm_config_wrapper() {
    local SDK_TARGET_SYSROOT="${SDK_PATH}/sysroots/armv8a-poky-linux"
    local LLVM_VER="${LLVM_VERSION}"
    local LLVM_PREFIX="${SDK_TARGET_SYSROOT}/usr"
    local LLVM_CONFIG_WRAPPER="${INSTALL_PREFIX}/bin/llvm-config-target"
    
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

generate_llvm_config_wrapper

#==============================================================================
# Step 7: Create pkg-config files
#==============================================================================

echo "========================================"
echo "Step 7: Creating pkg-config files"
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

#==============================================================================
# Step 8: Build Mesa native tools (mesa_clc, vtn_bindgen2, panfrost_compile)
#==============================================================================

echo "========================================"
echo "Step 8: Building Mesa native tools"
echo "========================================"

# Mesa native build directory under mesa-imx/build_native/mesa_native
BUILD_NATIVE_DIR="${NATIVE_ROOT_DIR}/mesa_native"
LLVM_NATIVE_PATH="${INSTALL_PREFIX}"

if [[ -f "${BUILD_NATIVE_DIR}/src/compiler/clc/mesa_clc" ]] && \
   [[ -f "${BUILD_NATIVE_DIR}/src/compiler/spirv/vtn_bindgen2" ]] && \
   [[ -f "${BUILD_NATIVE_DIR}/src/panfrost/clc/panfrost_compile" ]]; then
    echo "Native tools already exist, skipping"
else
    mkdir -p "${BUILD_NATIVE_DIR}"

    # Create llvm-config wrapper that handles shared-only LLVM builds
    # The real llvm-config returns build paths instead of install paths, so we fix that here
    LLVM_CONFIG_WRAPPER="${BUILD_NATIVE_DIR}/llvm-config"
    LLVM_PREFIX="${LLVM_NATIVE_PATH}"
    LLVM_LIBDIR="${LLVM_NATIVE_PATH}/lib"
    LLVM_INCLUDEDIR="${LLVM_NATIVE_PATH}/include"
    LLVM_BINDIR="${LLVM_NATIVE_PATH}/bin"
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
    export PATH="${BUILD_NATIVE_DIR}:${LLVM_NATIVE_PATH}/bin:${PATH}"
    export LD_LIBRARY_PATH="${LLVM_NATIVE_PATH}/lib:${LD_LIBRARY_PATH:-}"
    export PKG_CONFIG_PATH="${LLVM_NATIVE_PATH}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    export CMAKE_PREFIX_PATH="${LLVM_NATIVE_PATH}/lib/cmake:${CMAKE_PREFIX_PATH:-}"
    export LIBRARY_PATH="${LLVM_NATIVE_PATH}/lib:${LIBRARY_PATH:-}"

    # Unset cross-compilation variables
    unset CC CXX CPP LD AR NM STRIP PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR

    echo "LLVM_CONFIG: ${LLVM_CONFIG}"
    echo "LLVM Version: $(${LLVM_CONFIG} --version 2>/dev/null || echo 'not found')"

    if [[ ! -f "${BUILD_NATIVE_DIR}/build.ninja" ]]; then
        echo "Configuring native tools..."
        cd "${SCRIPT_DIR}"
        meson setup "${BUILD_NATIVE_DIR}" \
            -Dprefix="${BUILD_NATIVE_DIR}/install" \
            -Dmesa-clc=enabled \
            -Dinstall-mesa-clc=true \
            -Dgallium-drivers=panfrost \
            -Dvulkan-drivers= \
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

    echo "Building native tools (mesa_clc, vtn_bindgen2, panfrost_compile)..."
    ninja -C "${BUILD_NATIVE_DIR}" -j"${JOBS}" src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 src/panfrost/clc/panfrost_compile
fi

#==============================================================================
# Done
#==============================================================================

echo ""
echo "=========================================="
echo "Native tools build complete!"
echo "=========================================="
echo ""
echo "LLVM install directory: ${INSTALL_PREFIX}"
echo "Mesa native tools: ${BUILD_NATIVE_DIR}"
echo ""
echo "Now run:"
echo "  ./build_mesa_cross.sh"
