#!/bin/bash
# Mesa config and build script for i.MX Android platform.
# Auto install dependencies, config and build Mesa (offline compiler & driver).
# Auto deploy Mesa libs to imx proprietary, and generate git commit.

set -e

android_intermediates_dir=$(dirname $(realpath $0))
mesa_home_dir=$(dirname $android_intermediates_dir)
compiler_build_dir="${android_intermediates_dir}/build-compiler"
compiler_install_dir="/tmp/mesa-compiler"
driver_build_dir="${android_intermediates_dir}/build-android"
cross_file="$ANDROID_PRODUCT_OUT/obj/MESON_MESA3D_GEN/aosp_cross"
mesa_prebuilts="$ANDROID_BUILD_TOP/vendor/nxp/fsl-proprietary/gpu-mesa"
spirv_tools_path="/opt/spirv-tools-2024.1"

function help()
{
bn=`basename $0`

cat << EOF
Usage:
./${bn} <command> [options]

Typical Usage for clean and full build:
./${bn} -deps && ./${bn} -full
Typical Usage for Mesa driver build:
./${bn} -build driver

Commands:
  -config  [compiler|driver]        Configure compiler/driver
  -build   [compiler|driver]        Build compiler/driver
  -clean                            Clean build intermediates
  -full                             Run full compiler+driver configure+build and update
  -update                           Copy built libraries to mesa_prebuilts
  -deps                             Install all necessary dependencies
  -h, -help                         Show this help message
EOF
}

function check_android_env()
{
    if [ -z "$OUT" ] && [ -z "$ANDROID_BUILD_TOP" ];then
        echo "ENV is not ready! Please go to android source code root directory:"
        echo "source build/envsetup.sh"
        echo "lunch <target>"
        exit 1
    fi
}

function config_compiler()
{
    rm -rf "$compiler_build_dir"
    export PKG_CONFIG_PATH="$spirv_tools_path/lib/pkgconfig:$PKG_CONFIG_PATH"

    meson setup "${compiler_build_dir}" \
        -Dprefix="${compiler_install_dir}" \
        -Dbuildtype=release \
        -Dstrip=true \
        -Dplatforms= \
        -Dgallium-drivers= \
        -Dvulkan-drivers= \
        -Dmesa-clc=enabled \
        -Dinstall-mesa-clc=true \
        -Dtools=panfrost \
        -Dinstall-precomp-compiler=true \
        -Dallow-fallback-for=libdrm

    echo "Mesa offline compilers config completed successfully! --> ${compiler_build_dir}"
}

function build_compiler()
{
    if [[ ! -d "${compiler_build_dir}" ]]; then
        echo "Error: Build directory not found: ${compiler_build_dir}"
        echo "Please run '$0 -config compiler' first"
        exit 1
    fi

    meson install -C "${compiler_build_dir}"
    echo "Mesa offline compilers build/install completed successfully --> ${compiler_install_dir}"
}

function config_driver()
{
    check_android_env
    export PATH="${compiler_install_dir}/bin:${PATH}"
    unset PKG_CONFIG_PATH

    for cmd in mesa_clc panfrost_compile; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: $cmd not found in PATH!"
            echo "Please run: $0 -config compiler && $0 -build compiler"
            exit 1
        fi
    done

    rm -rf "$driver_build_dir"
    meson subprojects purge --confirm

    if [[ ! -f "${cross_file}" ]]; then
        BOARD_MESA3D_USES_MESON_BUILD=true \
        BOARD_MESA3D_GALLIUM_DRIVERS=panfrost \
        BOARD_MESA3D_VULKAN_DRIVERS=panfrost \
        ALLOW_MISSING_DEPENDENCIES=true \
        mm -j$(nproc) || true
    fi

    sdk_version=$("${ANDROID_BUILD_TOP}/build/soong/soong_ui.bash" --dumpvar-mode PLATFORM_SDK_VERSION)

    meson setup "${driver_build_dir}"                   \
        --cross-file "${cross_file}"                    \
        -Dbuildtype=release                             \
        -Dplatforms=android                             \
        -Dplatform-sdk-version="${sdk_version}"         \
        -Dgallium-drivers=panfrost                      \
        -Dvulkan-drivers=panfrost                       \
        -Dgbm=disabled                                  \
        -Dgbm-backends-path=/vendor/lib64               \
        -Degl=enabled                                   \
        -Dllvm=disabled                                 \
        -Dcpp_rtti=false                                \
        -Dlmsensors=disabled                            \
        -Dandroid-libbacktrace=disabled                 \
        -Dmesa-clc=system                               \
        -Dprecomp-compiler=system

    echo "Mesa driver config completed successfully! -->${driver_build_dir}"
}

function build_driver()
{
    if [[ ! -d "${driver_build_dir}" ]]; then
        echo "Error: Build directory not found: ${driver_build_dir}"
        echo "Please run '$0 -config driver' first"
        exit 1
    fi

    meson compile -C "${driver_build_dir}"

    echo "Build output:"
    find "${driver_build_dir}" -name "*.so" -type f

    echo "Mesa driver build completed successfully!"
}

function auto_commit()
{
    COMMIT_ID=`git rev-parse HEAD`
    COMMIT_BRANCH=`git rev-parse --abbrev-ref HEAD`
    TEMP_FILE=${android_intermediates_dir}/temp.txt
    git log -1 --pretty='%B' > ${TEMP_FILE}
    sed -i "s/Change-Id:.*//g" ${TEMP_FILE}
    sed -i "s/Reviewed-by:.*//g" ${TEMP_FILE}
    sed -i "s/Signed-off-by.*/Source git: mesa-imx.git\nSource branch: remotes\/origin\/${COMMIT_BRANCH}\nSource commit: ${COMMIT_ID}/g" ${TEMP_FILE}
    sed -i "s/ \[#nxp\]//g" ${TEMP_FILE}
    sed -i "s/ \[#ccc\]//g" ${TEMP_FILE}
    sed -i "s/ \[#arm\]//g" ${TEMP_FILE}

    cd $mesa_prebuilts
    git add *
    git commit -s -F ${TEMP_FILE}
    rm -rf ${TEMP_FILE}
}

function update_libs()
{
    check_android_env

    MESA_LIBS=(
        src/mesa/glapi/es2api/libGLESv2.so
        src/mesa/glapi/es1api/libGLESv1_CM.so
        src/egl/libEGL.so
        src/panfrost/vulkan/libvulkan_panfrost.so
        src/gallium/targets/dri/libgallium_dri.so
    )

    for lib in "${MESA_LIBS[@]}"; do
        mesa_lib=${driver_build_dir}/$lib
        if [ -f "${mesa_lib}" ];then
            cp "${mesa_lib}"  $mesa_prebuilts
        else
            echo "${mesa_lib} not exits"
        fi
    done

    auto_commit
}

function clean_intermediates()
{
    check_android_env
    rm -rf "$compiler_build_dir" "$compiler_install_dir" "${driver_build_dir}" "${cross_file}"
    echo "Clean mesa build intermediates successfully!"
}

function full_build()
{
    clean_intermediates
    config_compiler
    build_compiler
    config_driver
    build_driver
    update_libs
}

function install_deps()
{
    # Install system packages
    deps=(
        clang-15
        libclang-15-dev
        libclang-common-15-dev
        libclang-cpp15-dev
        libclc-dev
        libllvmspirvlib-15-dev
        llvm
        llvm-15
        llvm-15-dev
        llvm-spirv-15
        pkg-config
    )

    install_lists=()
    for pkg in "${deps[@]}"; do
        if ! dpkg -s "$pkg" &>/dev/null; then
            install_lists+=("$pkg")
        fi
    done

    if [[ ${#install_lists[@]} -eq 0 ]]; then
        echo "All system packages dependencies already installed"
    else
        echo "Installing: ${install_lists[*]}"
        sudo apt install -y "${install_lists[@]}"
    fi

    # Install SPIRV-Tools
    spirv_tools_expected_version="2024.1.1"

    if [[ -d "$spirv_tools_path" ]] && \
        PKG_CONFIG_PATH="$spirv_tools_path/lib/pkgconfig:$PKG_CONFIG_PATH" \
        pkg-config --exact-version="$spirv_tools_expected_version" SPIRV-Tools 2>/dev/null; then
        echo "SPIRV-Tools $spirv_tools_expected_version already installed"
    else
        echo "SPIRV-Tools not installed or version mismatch"
        cd /tmp
        rm -rf SPIRV-Tools
        git clone https://github.com/KhronosGroup/SPIRV-Tools.git
        cd SPIRV-Tools
        git checkout v2024.1
        python3 utils/git-sync-deps
        mkdir build && cd build
        cmake .. -DCMAKE_INSTALL_PREFIX=$spirv_tools_path -DCMAKE_BUILD_TYPE=Release
        make -j$(nproc)
        sudo make install
        sudo ldconfig
    fi
}

function main()
{
    if [ $# -eq 0 ]; then
        echo "no parameter specified, will directly exit after displaying help message"
        help; exit 1;
    fi

    cd ${mesa_home_dir}
    case "$1" in
        -h|-help)   help ;;
        -config|-build)
            case "$2" in
                compiler|driver) ${1#-}_$2 ;;
                *) echo "Invalid option: $2, valid option is: 'compiler|driver'"; exit 1 ;;
            esac
            shift ;;
        -clean)     clean_intermediates ;;
        -full)      full_build ;;
        -deps)      install_deps ;;
        -update)    update_libs ;;
        *)          echo "Error: Unknown option '$1'"; help; exit 1 ;;
    esac
}

main "$@"
