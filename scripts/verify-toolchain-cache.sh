#!/usr/bin/env bash
# Verify a restored toolchain cache; fall back to a cold build on any doubt.
# Inputs (env): CACHE_HIT (true/false), EXPECTED_GO_VERSION (e.g. 1.27,
#   from prepare.sh), OPENWRT_DIR (default: openwrt), GITHUB_OUTPUT (optional)
# Output: usable=true/false (stdout + $GITHUB_OUTPUT when set)
#
# Lessons baked in:
# - kdae 版 toolchain 缓存每轮 usable=false 回退冷编，原因是 verify 把
#   tc_stamp 当硬条件而实际 stamp 布局对不上。这里 tc_stamp 只做诊断，
#   硬条件是 gcc 能跑 + host Go 版本与 prepare 切的版本一致 + tools
#   stamp 存在；缺哪项打印哪项，别再静默回退。
# - GH 默认 shell bash -eo pipefail 下 ls 无匹配退出码 2 会杀步，
#   所有探测必须 || true 兜底，缺文件只应让 usable=false。
set -uo pipefail

OPENWRT_DIR="${OPENWRT_DIR:-openwrt}"
EXPECTED_GO_VERSION="${EXPECTED_GO_VERSION:-}"
usable=false

discard() {
  echo "::warning::toolchain cache incomplete/mismatched; discarding and rebuilding cold"
  rm -rf "$OPENWRT_DIR/staging_dir/host" "$OPENWRT_DIR/staging_dir/hostpkg" \
    "$OPENWRT_DIR"/staging_dir/toolchain-* "$OPENWRT_DIR/build_dir/host" \
    "$OPENWRT_DIR/build_dir/hostpkg" "$OPENWRT_DIR"/build_dir/toolchain-*
}

if [ "${CACHE_HIT:-false}" = "true" ]; then
  gcc_bin="$(find "$OPENWRT_DIR/staging_dir" -maxdepth 4 -type f \
    -name '*-openwrt-linux-*-gcc' 2>/dev/null | head -n1 || true)"
  go_bin="$(find "$OPENWRT_DIR/staging_dir/hostpkg/lib" -maxdepth 3 -type f \
    -path '*/bin/go' 2>/dev/null | head -n1 || true)"
  tools_stamp="$(ls "$OPENWRT_DIR"/staging_dir/host/stamp/.tools_compile* 2>/dev/null | head -n1 || true)"
  tc_stamp="$(ls "$OPENWRT_DIR"/staging_dir/toolchain-*/stamp/.toolchain_compile* 2>/dev/null | head -n1 || true)"
  host_stamps="$(find "$OPENWRT_DIR/staging_dir/host/stamp" -maxdepth 1 -type f 2>/dev/null | head -n1 || true)"
  echo "gcc=${gcc_bin:-MISSING} go=${go_bin:-MISSING}"
  echo "tools_stamp=${tools_stamp:-MISSING} tc_stamp=${tc_stamp:-MISSING} host_stamps=${host_stamps:-MISSING}"
  ls "$OPENWRT_DIR/staging_dir/" 2>/dev/null || true
  ls "$OPENWRT_DIR/staging_dir/host/stamp/" 2>/dev/null || true
  ls "$OPENWRT_DIR"/staging_dir/toolchain-*/stamp/ 2>/dev/null || true
  ls "$OPENWRT_DIR/staging_dir/hostpkg/lib/" 2>/dev/null || true

  ok=1
  if [ -z "$gcc_bin" ] || [ ! -x "$gcc_bin" ] || \
     ! "$gcc_bin" --version >/dev/null 2>&1; then
    echo "::warning::cached gcc missing or not runnable: ${gcc_bin:-none}"
    ok=0
  fi
  # host Go 必须与 prepare 切的 GO_DEFAULT_VERSION 一致：key 已含 Go
  # 版本，这里再验一次，防恢复到 golang 切换前的 1.26 hostpkg
  # （xray-core go.mod 要求 go >= 1.27，run #1 教训）。
  go_ver=""
  if [ -n "$go_bin" ] && [ -x "$go_bin" ]; then
    go_ver="$("$go_bin" version 2>/dev/null | grep -oE 'go[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n1 || true)"
  fi
  echo "cached go version: ${go_ver:-unknown} (expected go${EXPECTED_GO_VERSION:-?}.x)"
  if [ -z "$go_ver" ]; then
    echo "::warning::cached host Go missing/not runnable; cache was saved before golang/host prebuild or is incomplete"
    ok=0
  elif [ -n "$EXPECTED_GO_VERSION" ]; then
    case "$go_ver" in
      "go${EXPECTED_GO_VERSION}"|"go${EXPECTED_GO_VERSION}."*) ;;
      *)
        echo "::warning::cached Go $go_ver != expected go${EXPECTED_GO_VERSION}.x (stale hostpkg from before GO_DEFAULT_VERSION switch)"
        ok=0
        ;;
    esac
  fi
  if [ -z "$tools_stamp" ] && [ -z "$host_stamps" ]; then
    echo "::warning::no tools stamp in cache; make would rebuild host tools anyway"
    ok=0
  fi
  if [ -z "$tc_stamp" ]; then
    echo "::warning::no .toolchain_compile stamp found (diagnostic only, not fatal; gcc/go/tools checks decide)"
  fi

  if [ "$ok" -eq 1 ]; then
    # 源码刚 checkout，mtime 比恢复的 stamp 新，timestamp.pl 会判定
    # tools/toolchain 需重编；touch 全部 stamp/.built 到当前时间。
    for d in "$OPENWRT_DIR/staging_dir/host/stamp" \
             "$OPENWRT_DIR"/staging_dir/toolchain-*/stamp \
             "$OPENWRT_DIR/build_dir/host" \
             "$OPENWRT_DIR/build_dir/hostpkg" \
             "$OPENWRT_DIR"/build_dir/toolchain-*; do
      if [ -d "$d" ]; then
        find "$d" \( -name '.built*' -o -name '.*_compile*' \) \
          -exec touch {} + 2>/dev/null || true
      fi
    done
    "$gcc_bin" --version | head -n1 || true
    "$go_bin" version || true
    du -sh "$OPENWRT_DIR/staging_dir/host" "$OPENWRT_DIR/staging_dir/hostpkg" \
      "$OPENWRT_DIR"/staging_dir/toolchain-* "$OPENWRT_DIR/build_dir/host" \
      "$OPENWRT_DIR/build_dir/hostpkg" "$OPENWRT_DIR"/build_dir/toolchain-* \
      2>/dev/null || true
    usable=true
  else
    discard
  fi
else
  echo "toolchain cache miss; cold build (this run saves the cache for the next)"
fi

echo "usable=$usable"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "usable=$usable" >> "$GITHUB_OUTPUT"
fi
