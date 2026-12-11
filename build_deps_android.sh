#!/usr/bin/env bash
# 交叉编译 Android arm64 需要的 zlib / libelf / libbpf。
#
# 与上游版本的差别（只做加固，构建参数未改动）：
#   1. 每个源码包下载后都会用 `tar tf` 校验，坏包/HTML错误页不会当成源码包去解压；
#   2. 下载失败会自动重试，并准备备用镜像（elfutils 走 sourceware + kernel.org 镜像）；
#   3. 脚本任意一行出错都会打印行号和具体命令，方便定位；
#   4. libbpf 的 git clone 也会重试。
set -euo pipefail

trap 'rc=$?; echo "" >&2; echo "[hideport] BUILD FAILED at line $LINENO (exit $rc): $BASH_COMMAND" >&2' ERR

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPS_DIR="${DEPS_DIR:-$ROOT/deps}"
PREFIX="${PREFIX:-$DEPS_DIR/android-arm64}"
ANDROID_API="${ANDROID_API:-26}"
ANDROID_NDK="${ANDROID_NDK:-${ANDROID_NDK_HOME:-}}"
JOBS="${JOBS:-$(nproc)}"
# 固定 libbpf 版本：master 的 src/gen_loader.c 用了 BPF_JMP_A / BPF_JMP32_A，
# 这两个宏来自内核内部头文件 include/linux/filter.h，Android NDK 的 UAPI 头里没有，
# 用 NDK 编译 master 会直接报 "call to undeclared function 'BPF_JMP_A'" 而失败。
# v1.8.0 是当前最新的正式发布版，仍然可以正常交叉编译。
LIBBPF_TAG="${LIBBPF_TAG:-v1.8.0}"

if [[ -z "$ANDROID_NDK" ]]; then
    echo "Set ANDROID_NDK or ANDROID_NDK_HOME to your Android NDK path." >&2
    exit 1
fi

HOST_TAG="linux-x86_64"
TOOLCHAIN="$ANDROID_NDK/toolchains/llvm/prebuilt/$HOST_TAG"
export AR="$TOOLCHAIN/bin/llvm-ar"
export AS="$TOOLCHAIN/bin/llvm-as"
export CC="$TOOLCHAIN/bin/aarch64-linux-android${ANDROID_API}-clang"
export CXX="$TOOLCHAIN/bin/aarch64-linux-android${ANDROID_API}-clang++"
export LD="$TOOLCHAIN/bin/ld.lld"
export RANLIB="$TOOLCHAIN/bin/llvm-ranlib"
export STRIP="$TOOLCHAIN/bin/llvm-strip"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
export UAPI_COMPAT_CFLAGS="-D__user= -D__force= -D__iomem= -D__must_check= -DSHT_GNU_verdef=0x6ffffffd -DSHT_GNU_verneed=0x6ffffffe -DSHT_GNU_versym=0x6fffffff"
export CFLAGS="${CFLAGS:-} -fPIC $UAPI_COMPAT_CFLAGS"
export CPPFLAGS="${CPPFLAGS:-} -I$PREFIX/include"
export LDFLAGS="${LDFLAGS:-}"

if [[ ! -x "$CC" ]]; then
    echo "Android NDK toolchain not found: $CC" >&2
    echo "Current ANDROID_NDK=$ANDROID_NDK" >&2
    exit 1
fi

mkdir -p "$DEPS_DIR/src" "$PREFIX"
cd "$DEPS_DIR/src"

mkdir -p "$PREFIX/include"
if [[ ! -f "$PREFIX/include/libintl.h" ]]; then
    cat > "$PREFIX/include/libintl.h" <<'EOF_STUB'
#ifndef HIDEPORT_STUB_LIBINTL_H
#define HIDEPORT_STUB_LIBINTL_H

#define gettext(String) (String)
#define dgettext(Domain, String) (String)
#define dcgettext(Domain, String, Category) (String)
#define ngettext(String1, String2, N) ((N) == 1 ? (String1) : (String2))
#define dngettext(Domain, String1, String2, N) ((N) == 1 ? (String1) : (String2))
#define dcngettext(Domain, String1, String2, N, Category) ((N) == 1 ? (String1) : (String2))
#define textdomain(Domain) (Domain)
#define bindtextdomain(Domain, Directory) (Directory)
#define bind_textdomain_codeset(Domain, Codeset) (Codeset)

#endif
EOF_STUB
fi

tar_extract() {
    tar --no-same-owner --no-same-permissions -m -xf "$1"
}

tar_topdir() {
    local list_file
    local first

    list_file="$(mktemp)"
    tar tf "$1" > "$list_file"
    IFS= read -r first < "$list_file"
    rm -f "$list_file"
    first="${first%%/*}"

    if [[ -z "$first" ]]; then
        echo "Failed to detect top-level directory in $1" >&2
        return 1
    fi

    printf '%s\n' "$first"
}

# 判断一个文件是不是可以正常解压的 tar 包（自动识别 gz / bz2）
archive_ok() {
    [[ -s "$1" ]] || return 1
    tar tf "$1" >/dev/null 2>&1
}

# fetch_archive <名字> <保存路径> <url> [备用url...]
# 下载 + 校验 + 失败重试；只有校验通过的包才会留下。
fetch_archive() {
    local name="$1"
    local archive="$2"
    shift 2

    if archive_ok "$archive"; then
        echo "==> $name: using cached $(basename "$archive")"
        return 0
    fi
    rm -f "$archive"

    local url attempt rc
    for url in "$@"; do
        for attempt in 1 2 3; do
            echo "==> $name: downloading (try $attempt) $url"
            rc=0
            curl -fL --retry 2 --retry-delay 3 --connect-timeout 20 \
                -o "$archive.part" "$url" || rc=$?

            if [[ $rc -eq 0 ]] && archive_ok "$archive.part"; then
                mv -f "$archive.part" "$archive"
                return 0
            fi

            if [[ $rc -ne 0 ]]; then
                echo "!! $name: curl exited with $rc" >&2
            else
                echo "!! $name: downloaded file is not a valid archive" >&2
            fi
            rm -f "$archive.part"
            sleep 3
        done
    done

    echo "!! $name: all download attempts failed." >&2
    return 1
}

if [[ ! -f "$PREFIX/lib/libz.a" ]]; then
    echo "==> Building zlib"
    fetch_archive zlib "$DEPS_DIR/src/zlib-1.3.1.tar.gz" \
        "https://zlib.net/fossils/zlib-1.3.1.tar.gz" \
        "https://zlib.net/zlib-1.3.1.tar.gz" \
        "https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz"
    zlib_dir="$(tar_topdir "$DEPS_DIR/src/zlib-1.3.1.tar.gz")"
    rm -rf "$zlib_dir"
    tar_extract "$DEPS_DIR/src/zlib-1.3.1.tar.gz"
    (
        cd "$zlib_dir"
        CHOST=aarch64-linux-android ./configure --static --prefix="$PREFIX"
        make -j"$JOBS"
        make install
    )
fi

if [[ ! -f "$PREFIX/lib/libelf.a" ]]; then
    echo "==> Building elfutils libelf"
    fetch_archive elfutils "$DEPS_DIR/src/elfutils-0.191.tar.bz2" \
        "https://sourceware.org/elfutils/ftp/0.191/elfutils-0.191.tar.bz2" \
        "https://mirrors.kernel.org/sourceware/elfutils/0.191/elfutils-0.191.tar.bz2"
    elfutils_dir="$(tar_topdir "$DEPS_DIR/src/elfutils-0.191.tar.bz2")"
    rm -rf "$elfutils_dir"
    tar_extract "$DEPS_DIR/src/elfutils-0.191.tar.bz2"
    (
        cd "$elfutils_dir"
        ac_cv_search_argp_parse='none required' \
        ac_cv_func_argp_parse=yes \
        ac_cv_search__obstack_free='none required' \
        ac_cv_func__obstack_free=yes \
        CPPFLAGS="$CPPFLAGS" \
        ./configure \
            --host=aarch64-linux-android \
            --prefix="$PREFIX" \
            --disable-debuginfod \
            --disable-libdebuginfod \
            --disable-debuginfod-urls \
            --disable-nls \
            --disable-shared \
            --enable-static \
            --without-bzlib \
            --without-lzma \
            --without-zstd
        make -j"$JOBS" -C libelf CPPFLAGS="$CPPFLAGS" libelf.a
        install -d "$PREFIX/lib" "$PREFIX/include"
        install -m 0644 libelf/libelf.a "$PREFIX/lib/libelf.a"
        install -m 0644 libelf/libelf.h libelf/gelf.h libelf/nlist.h "$PREFIX/include/"
        install -d "$PREFIX/lib/pkgconfig"
        cat > "$PREFIX/lib/pkgconfig/libelf.pc" <<EOF_PC
prefix=$PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libelf
Description: ELF object file access library
Version: 0.191
Libs: -L\${libdir} -lelf
Cflags: -I\${includedir}
EOF_PC
    )
fi

if [[ -f "$PREFIX/lib/libelf.a" && ! -f "$PREFIX/lib/pkgconfig/libelf.pc" ]]; then
    install -d "$PREFIX/lib/pkgconfig"
    cat > "$PREFIX/lib/pkgconfig/libelf.pc" <<EOF_PC
prefix=$PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: libelf
Description: ELF object file access library
Version: 0.191
Libs: -L\${libdir} -lelf
Cflags: -I\${includedir}
EOF_PC
fi

if [[ ! -f "$PREFIX/lib/libbpf.a" ]]; then
    echo "==> Building libbpf $LIBBPF_TAG"
    LIBBPF_DIR="$DEPS_DIR/src/libbpf-$LIBBPF_TAG"
    if [[ ! -d "$LIBBPF_DIR/.git" ]]; then
        rm -rf "$LIBBPF_DIR"
        attempt=0
        until git clone --depth 1 --branch "$LIBBPF_TAG" \
                https://github.com/libbpf/libbpf.git "$LIBBPF_DIR"; do
            attempt=$((attempt + 1))
            if [[ $attempt -ge 3 ]]; then
                echo "!! libbpf: git clone failed 3 times." >&2
                exit 1
            fi
            echo "!! libbpf: clone failed, retrying ($attempt/3)" >&2
            rm -rf "$LIBBPF_DIR"
            sleep 5
        done
    fi
    (
        cd "$LIBBPF_DIR/src"
        make -j"$JOBS" \
            CC="$CC" \
            AR="$AR" \
            RANLIB="$RANLIB" \
            BUILD_STATIC_ONLY=1 \
            OBJDIR=build \
            PREFIX="$PREFIX" \
            INCLUDEDIR="$PREFIX/include" \
            LIBDIR="$PREFIX/lib" \
            UAPIDIR="$PREFIX/include" \
            CFLAGS="-I$PREFIX/include -fPIC $UAPI_COMPAT_CFLAGS" \
            LDFLAGS="-L$PREFIX/lib"
        make install \
            BUILD_STATIC_ONLY=1 \
            OBJDIR=build \
            PREFIX="$PREFIX" \
            INCLUDEDIR="$PREFIX/include" \
            LIBDIR="$PREFIX/lib" \
            UAPIDIR="$PREFIX/include"
    )
fi

if [[ ! -f "$PREFIX/lib/libbpf.a" ]]; then
    echo "!! libbpf.a was not produced; cannot continue." >&2
    exit 1
fi

cat <<EOF
Dependencies are ready:
  PREFIX=$PREFIX
  LIBBPF_INCLUDE_DIR=$PREFIX/include
  LIBBPF_LIBRARY=$PREFIX/lib/libbpf.a
  LIBELF_LIBRARY=$PREFIX/lib/libelf.a
  ZLIB_LIBRARY=$PREFIX/lib/libz.a

To build hideport:
  export ANDROID_NDK="$ANDROID_NDK"
  export LIBBPF_SRC="$PREFIX"
  export LIBBPF_HEADERS="$PREFIX/include"
  export LIBBPF_LIBDIR="$PREFIX/lib"
  export BPFTOOL="${BPFTOOL:-bpftool}"
  ./build.sh
EOF
