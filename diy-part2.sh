#!/bin/bash
#
# diy-part2.sh —— 在 .config 已就位后执行（workflow 中已 cd openwrt）
#
# 本脚本做两件事：
#   1. 把 patches/ 目录按源码树结构镜像进去（通用补丁机制）
#   2. 修正 libgcc 版本号（原有逻辑）
#
# 补丁目录约定（方案二：路径镜像）
#   patches/<target>/patches-<kver>/*.patch
#     → 拷入 target/linux/<target>/patches-<kver>/
#   patches/<target>/<subtarget>/patches-<kver>/*.patch
#     → 拷入 target/linux/<target>/<subtarget>/patches-<kver>/
#   依次类推；路径写法与源码树完全一致。
#
#   files/**  → 拷入 target/linux/**（整文件覆盖，可选）
#
# 该约定与 target 名、内核版本解耦：换设备只需新建对应目录，
# 无需修改本脚本。

# 注意：此处不用 set -e，避免单个补丁预检失败导致整个构建无提示中断；
# 所有错误都显式判断并给出提示。但补丁格式错误视为致命错误。
set -o pipefail 2>/dev/null || true

echo "==============================================="
echo " diy-part2: 应用自定义补丁"
echo "==============================================="

# 仓库根 = 本脚本所在目录（workflow 用绝对路径调用）
REPO_ROOT=$(cd "$(dirname "$0")" && pwd)
echo "  仓库根: $REPO_ROOT"
echo "  当前目录: $(pwd)"

# 确认在源码树内
if [ ! -d "target/linux" ]; then
    echo "  [ERROR] 当前目录不在 OpenWrt 源码根（找不到 target/linux）"
    exit 1
fi

# ---------------------------------------------------------------
# 1) 应用 patches/ 目录
# ---------------------------------------------------------------
LANDS=0      # 落点目录数
TOTAL=0      # 补丁总数

apply_patches() {
    local patches_root="$REPO_ROOT/patches"

    if [ ! -d "$patches_root" ]; then
        echo "  patches/ 不存在，跳过"
        return 0
    fi

    # 收集所有 patches-* 目录（用 find 输出到临时文件，兼容 sh）
    local tmplist="/tmp/_diy_patch_dirs.txt"
    find "$patches_root" -type d -name 'patches-*' > "$tmplist" 2>/dev/null

    if [ ! -s "$tmplist" ]; then
        echo "  未找到任何 patches-* 目录"
        rm -f "$tmplist"
        return 0
    fi

    local srcdir rel destdir parent n base p
    while IFS= read -r srcdir; do
        [ -d "$srcdir" ] || continue

        # 相对 patches/ 的路径，如 rockchip/patches-6.12
        rel=${srcdir#"$patches_root"/}
        destdir="target/linux/$rel"
        parent=$(dirname "$destdir")

        if [ ! -d "$parent" ]; then
            echo "  [skip] $rel（父目录 $parent 不存在）"
            continue
        fi

        mkdir -p "$destdir"
        n=0
        for p in "$srcdir"/*.patch; do
            [ -f "$p" ] || continue
            base=$(basename "$p")

            # 格式预检：必须有 --- a/ 与 +++ b/ 前缀
            if ! grep -q '^--- a/' "$p" || ! grep -q '^+++ b/' "$p"; then
                echo "  [ERROR] 补丁格式不合规（缺 a/ b/ 前缀）: $base"
                rm -f "$tmplist"
                return 1
            fi

            cp -f "$p" "$destdir/$base"
            echo "    + $rel/$base"
            n=$((n + 1))
            TOTAL=$((TOTAL + 1))
        done

        if [ "$n" -gt 0 ]; then
            echo "  [OK] $rel → $destdir ($n 个)"
            LANDS=$((LANDS + 1))
        else
            echo "  [--] $rel 下无 .patch"
        fi
    done < "$tmplist"

    rm -f "$tmplist"
    return 0
}

# ---------------------------------------------------------------
# 2) 应用 files/ 覆盖层（可选，整文件替换）
# ---------------------------------------------------------------
apply_files() {
    local files_root="$REPO_ROOT/files"

    if [ ! -d "$files_root" ]; then
        return 0
    fi

    echo "  应用 files/ 覆盖层:"
    local tmplist="/tmp/_diy_files.txt"
    find "$files_root" -type f > "$tmplist" 2>/dev/null

    local srcfile rel dest parent
    while IFS= read -r srcfile; do
        [ -f "$srcfile" ] || continue
        rel=${srcfile#"$files_root"/}
        dest="target/linux/$rel"
        parent=$(dirname "$dest")
        if [ ! -d "$parent" ]; then
            echo "    [skip] $rel（目标目录不存在）"
            continue
        fi
        mkdir -p "$parent"
        cp -f "$srcfile" "$dest"
        echo "    > $rel"
    done < "$tmplist"

    rm -f "$tmplist"
    return 0
}

if ! apply_patches; then
    echo "  [FATAL] 补丁应用失败（格式错误）"
    exit 1
fi
apply_files

echo "  补丁结果: $LANDS 个落点目录, $TOTAL 个补丁"

# ---------------------------------------------------------------
# 3) 列出已落位的补丁，便于日志核对
# ---------------------------------------------------------------
echo ""
echo "  已落位补丁清单:"
find target/linux -name '099-*' -o -name '8??-*' -o -name '9??-*' 2>/dev/null | grep -v '/generic/' | sort | head -20 | while IFS= read -r f; do
    echo "    $f"
done

# ---------------------------------------------------------------
# 4) 修正 libgcc 版本号（原有逻辑）
# ---------------------------------------------------------------
echo ""
echo "==============================================="
echo " diy-part2: 修正 libgcc 版本号"
echo "==============================================="

TOOLCHAIN_MK="package/libs/toolchain/Makefile"
GCC_BIN=$(command -v aarch64-openwrt-linux-musl-gcc || command -v arm-openwrt-linux-musl-gcc || command -v gcc)
GCC_VER=$("$GCC_BIN" -dumpversion 2>/dev/null | cut -d. -f1-3)

if [ -n "$GCC_VER" ] && [ -f "$TOOLCHAIN_MK" ] \
   && grep -qE '^PKG_VERSION[[:space:]]*:=[[:space:]]*unknown' "$TOOLCHAIN_MK"; then
    sed -i "s/^PKG_VERSION[[:space:]]*:=.*/PKG_VERSION:=$GCC_VER/" "$TOOLCHAIN_MK"
    rm -rf build_dir/target-*/toolchain
    echo "  PKG_VERSION 修正为 $GCC_VER"
else
    echo "  libgcc 版本号无需修正"
fi

echo ""
echo "diy-part2 完成"
