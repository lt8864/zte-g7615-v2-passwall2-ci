#!/usr/bin/env bash
# Prepare a ZWRT tree for ZTE G7615 + G7615V2 + PassWall2 (Xray + sing-box).
# Inputs (env): OPENWRT_DIR, PASSWALL2_SRC, PASSWALL_PKGS_DIR, DAEUNIVERSE_PKGS_DIR,
#               CONFIG_SEED,
#               OVERLAY_DIR, META_DIR, DISABLE_FLOW_OFFLOAD (true/false)
set -euo pipefail

: "${OPENWRT_DIR:?}" "${PASSWALL2_SRC:?}" "${PASSWALL_PKGS_DIR:?}" \
  "${DAEUNIVERSE_PKGS_DIR:?}" \
  "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
META_DIR="${META_DIR:-$OPENWRT_DIR/../artifacts-meta}"
mkdir -p "$META_DIR"
export GIT_TERMINAL_PROMPT=0

cd "$OPENWRT_DIR"

# --- 1. Fail fast: profile and package definitions must exist ---
for dev in zte_g7615 zte_g7615v2; do
  if ! grep -Rqs "define Device/${dev}$" target/linux/zte/image/ 2>/dev/null; then
    echo "::error::Device/${dev} not found in target/linux/zte/image (wrong repo/branch?)."
    echo "G7615-family profiles present (do NOT substitute g7615a/g7615av5):"
    grep -rhoE 'define Device/[A-Za-z0-9_-]*g7615[A-Za-z0-9_-]*' \
      target/linux/zte/image/ 2>/dev/null | sort -u || true
    exit 1
  fi
done

# PassWall2 本体 + 注入的依赖包定义必须齐全。注入清单与 config 种子对应：
# 双内核 xray-core/sing-box、chinadns-ng（nftables 透明代理 select）、
# geoview/tcping/v2ray-geodata（LUCI_DEPENDS 硬依赖）、可选组件
# shadowsocksr-libev/simple-obfs/v2ray-plugin。
# shadowsocks-rust 不注入（run #3 教训）：SS-Rust 客户端已关，它拉
# rust/host 现场编 Rust 工具链且在 world 失败；SS 走 Xray/sing-box。
# haproxy、lyaml 不在 passwall-packages 仓库里，走 ZWRT feeds（见第 3 步断言）。
INJECT_PKGS="chinadns-ng geoview shadowsocksr-libev \
simple-obfs sing-box tcping v2ray-geodata v2ray-plugin xray-core"
test -f "$PASSWALL2_SRC/luci-app-passwall2/Makefile"
for name in $INJECT_PKGS; do
  test -f "$PASSWALL_PKGS_DIR/$name/Makefile"
done
grep -m1 '^PKG_VERSION' "$PASSWALL2_SRC/luci-app-passwall2/Makefile" || true
# daeuniverse 包定义（固定提交）只用两个：vmlinux-btf-builtin 进固件，
# vmlinux-btf 真包定义供 workflow 固件后单独编 detached BTF apk。
for name in vmlinux-btf vmlinux-btf-builtin; do
  test -f "$DAEUNIVERSE_PKGS_DIR/$name/Makefile"
done
# 符号名防漂移：Basic_Core_All / Nftables_Transparent_Proxy 必须还在上游
# Makefile 里，否则种子里的符号会被 defconfig 静默丢弃、编出没内核的固件。
for sym in Basic_Core_All Nftables_Transparent_Proxy \
           INCLUDE_Haproxy INCLUDE_Shadowsocks_Rust_Client \
           INCLUDE_ShadowsocksR_Libev_Client INCLUDE_Simple_Obfs \
           INCLUDE_V2ray_Plugin; do
  if ! grep -q "PACKAGE_\$(PKG_NAME)_${sym}" \
       "$PASSWALL2_SRC/luci-app-passwall2/Makefile"; then
    echo "::error::luci-app-passwall2 option ${sym} not found upstream; config seed symbols are stale."
    exit 1
  fi
done

# --- 2. Feeds (ZWRT feeds.conf.default 已锁定 commit，不要改成浮动分支) ---
./scripts/feeds update -a
./scripts/feeds install -a

# feed 里若也有同名包（immortalwrt packages feed 自带 sing-box/xray-core 等），
# 删符号链接，避免选到 feed 版而非注入的 passwall-packages 版（版本要与
# PassWall2 上游配套）。只删注入清单 + luci-app-passwall2 本体。
for name in luci-app-passwall2 $INJECT_PKGS vmlinux-btf vmlinux-btf-builtin; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done

# --- 2b. Go 版本：xray-core 26.12.22 的 go.mod 要求 go >= 1.27，sing-box
# 1.14.11 要求 1.26；ZWRT 锁定 feed 的 GO_DEFAULT_VERSION=1.26（run #1
# 因此在 xray 编译步失败），但同一 feed 已带 golang1.27 包。把默认值切到
# feed 里最高的 golang1.x（与 immortalwrt packages master 已切 1.27 的做法
# 一致），所有用 golang/host 的包统一走新版，只编一份 host Go，不降级内核。
# 断言在 prepare 阶段 fail-fast，别等 toolchain 编完才暴露。
GO_VALUES="feeds/packages/lang/golang/golang-values.mk"
test -f "$GO_VALUES"
go_default_before="$(grep -m1 '^GO_DEFAULT_VERSION:=' "$GO_VALUES" | cut -d= -f2)"
go_max="$(find feeds/packages/lang/golang -maxdepth 1 -type d -name 'golang1.*' \
  -printf '%f\n' 2>/dev/null | sed 's/^golang//' | sort -V | tail -n1 || true)"
echo "golang: feed GO_DEFAULT_VERSION=$go_default_before, highest available=$go_max"
if [ -z "$go_max" ] || \
   [ "$(printf '1.27\n%s\n' "$go_max" | sort -V | head -n1)" != "1.27" ]; then
  echo "::error::feed has no golang >= 1.27 (highest: ${go_max:-none}); xray-core go.mod requires go >= 1.27. Inject a newer golang package or pin passwall-packages to a go1.26-compatible commit."
  exit 1
fi
test -f "feeds/packages/lang/golang/golang${go_max}/Makefile"
sed -i "s/^GO_DEFAULT_VERSION:=.*/GO_DEFAULT_VERSION:=${go_max}/" "$GO_VALUES"
if ! grep -qx "GO_DEFAULT_VERSION:=${go_max}" "$GO_VALUES"; then
  echo "::error::failed to set GO_DEFAULT_VERSION:=${go_max} in $GO_VALUES"
  grep -n '^GO_DEFAULT_VERSION' "$GO_VALUES" || true
  exit 1
fi
# 注入的 Go 包必须走 golang/host（吃上面的默认值）或显式 golang${go_max}/host，
# 若上游改成钉死旧版 golang1.26/host，这里直接报错而不是编到一半才失败。
for name in xray-core sing-box geoview v2ray-plugin; do
  if grep -qE 'PKG_BUILD_DEPENDS.*golang1\.[0-9]+/host' \
       "$PASSWALL_PKGS_DIR/$name/Makefile" && \
     ! grep -q "golang${go_max}/host" "$PASSWALL_PKGS_DIR/$name/Makefile"; then
    echo "::error::$name pins an older golang/host in its Makefile; check its go.mod requirement against go $go_max."
    grep -E 'PKG_BUILD_DEPENDS' "$PASSWALL_PKGS_DIR/$name/Makefile" || true
    exit 1
  fi
done
echo "golang: GO_DEFAULT_VERSION set to $go_max (>= xray-core go.mod 1.27 requirement)"
# 输出给 workflow：toolchain 缓存 key 含 Go 版本、verify 断言 cached
# host Go 版本一致，防恢复到切换 GO_DEFAULT_VERSION 前的旧 hostpkg。
echo "$go_max" > "$META_DIR/go-version.txt"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "go_version=$go_max" >> "$GITHUB_OUTPUT"
fi

# --- 3. Inject packages ---
mkdir -p package/passwall2
rm -rf package/passwall2/luci-app-passwall2
cp -a "$PASSWALL2_SRC/luci-app-passwall2" package/passwall2/luci-app-passwall2
for name in $INJECT_PKGS; do
  rm -rf "package/passwall2/$name"
  cp -a "$PASSWALL_PKGS_DIR/$name" "package/passwall2/$name"
done

mkdir -p package/daeuniverse
for name in vmlinux-btf vmlinux-btf-builtin; do
  rm -rf "package/daeuniverse/$name"
  cp -a "$DAEUNIVERSE_PKGS_DIR/$name" "package/daeuniverse/$name"
done

# --- 3b. Kernel fragment: ZWRT 默认 config-7.3 没有 DEBUG_INFO_BTF ---
# 为 NaiLink/dae CO-RE eBPF 补 BTF（与 honk-inbound 版同一套符号清单）。
# 种子 config 的 CONFIG_KERNEL_* 与这里的 fragment 双写，内核编完后
# workflow 再查生成 .config。XDP_SOCKETS 是 dae 常用项，一并开。
set_kernel_symbol() {
  local file="$1" sym="$2" val="$3"
  if grep -qE "^(# )?${sym}(=| is not set)" "$file"; then
    if [ "$val" = "n" ]; then
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@# ${sym} is not set@" "$file"
    else
      sed -i -E "s@^(# )?${sym}(=.*| is not set)@${sym}=${val}@" "$file"
    fi
  elif [ "$val" = "n" ]; then
    echo "# ${sym} is not set" >> "$file"
  else
    echo "${sym}=${val}" >> "$file"
  fi
}
shopt -s nullglob
kernel_configs=(target/linux/zte/config-* target/linux/zte/*/config-*)
if [ "${#kernel_configs[@]}" -eq 0 ]; then
  echo "::error::No target/linux/zte/**/config-* found; cannot enable kernel BTF."
  exit 1
fi
for f in "${kernel_configs[@]}"; do
  [ -f "$f" ] || continue
  echo "kernel fragment: $f"
  for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
             CONFIG_NET_SCHED CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS \
             CONFIG_NET_EGRESS CONFIG_NET_NS CONFIG_BPF_EVENTS \
             CONFIG_XDP_SOCKETS CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF \
             CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE; do
    set_kernel_symbol "$f" "$sym" y
  done
  set_kernel_symbol "$f" CONFIG_DEBUG_INFO_REDUCED n
done
grep -H -E '^CONFIG_(DEBUG_INFO|DEBUG_INFO_BTF|BPF|BPF_SYSCALL|BPF_JIT|CGROUP_BPF|XDP_SOCKETS)=' \
  "${kernel_configs[@]}" || true
if ! grep -qsx 'CONFIG_DEBUG_INFO_BTF=y' "${kernel_configs[@]}"; then
  echo "::error::CONFIG_DEBUG_INFO_BTF=y not present in any zte kernel fragment after edit"
  exit 1
fi

# haproxy（INCLUDE_Haproxy select）与 lyaml（LUCI_DEPENDS）不在注入清单里，
# 必须由 feeds 提供；缺了就在这里 fail-fast，别等 defconfig 静默丢符号。
for name in haproxy lyaml; do
  if ! find package/feeds package -maxdepth 3 -name "$name" \
       \( -type l -o -type d \) 2>/dev/null | grep -q .; then
    echo "::error::${name} not found in feeds or package/; PassWall2 needs it (haproxy=INCLUDE_Haproxy, lyaml=LUCI_DEPENDS)."
    exit 1
  fi
done

# --- 4. Files overlay: (可选) 关闭 flow offload ---
# overlay: bpffs 开机挂载（dae/NaiLink 需要）+ flow offload 关闭。
# NPU 硬件卸载的流可能绕过 nftables tproxy，透明代理分流失效。
mkdir -p files
cp -a "$OVERLAY_DIR/." files/
chmod +x files/etc/init.d/bpffs 2>/dev/null || true
if [ "${DISABLE_FLOW_OFFLOAD:-true}" = "true" ]; then
  chmod +x files/etc/uci-defaults/99-passwall2-flow-offload 2>/dev/null || true
  echo "overlay: disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-passwall2-flow-offload
  echo "overlay: flow offloading left at ZWRT default (test PassWall2 carefully)"
fi

# --- 5. Config seed + defconfig + assertions ---
cp "$CONFIG_SEED" .config
make defconfig

fail=0
for sym in \
  CONFIG_TARGET_zte \
  CONFIG_TARGET_zte_zx279133 \
  CONFIG_TARGET_MULTI_PROFILE \
  CONFIG_TARGET_PER_DEVICE_ROOTFS \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615 \
  CONFIG_TARGET_DEVICE_zte_zx279133_DEVICE_zte_g7615v2 \
  CONFIG_DEVEL \
  CONFIG_CCACHE \
  CONFIG_PACKAGE_luci-app-passwall2 \
  CONFIG_PACKAGE_luci-app-passwall2_Basic_Core_All \
  CONFIG_PACKAGE_luci-app-passwall2_Nftables_Transparent_Proxy \
  CONFIG_PACKAGE_xray-core \
  CONFIG_PACKAGE_sing-box \
  CONFIG_PACKAGE_chinadns-ng \
  CONFIG_PACKAGE_dnsmasq-full \
  CONFIG_PACKAGE_geoview \
  CONFIG_PACKAGE_v2ray-geoip \
  CONFIG_PACKAGE_v2ray-geosite \
  CONFIG_PACKAGE_tcping \
  CONFIG_PACKAGE_haproxy \
  CONFIG_PACKAGE_shadowsocksr-libev-ssr-local \
  CONFIG_PACKAGE_simple-obfs-client \
  CONFIG_PACKAGE_v2ray-plugin \
  CONFIG_PACKAGE_kmod-nft-tproxy \
  CONFIG_PACKAGE_kmod-nft-socket \
  CONFIG_PACKAGE_vmlinux-btf-builtin \
  CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf \
  CONFIG_PACKAGE_kmod-veth \
  CONFIG_KERNEL_DEBUG_INFO_BTF
do
  if ! grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y was dropped by defconfig (unmet dependency or wrong feed/profile)."
    grep -E "^#? ?${sym}(=| is not set)" .config || true
    fail=1
  fi
done

# 不要 honk/daed/mihomo，也不要 iptables 透明代理那一套（体积+冲突）。
# SS-Rust 客户端/服务端也不要（run #3：rust/host 在 world 编译失败；
# 上游 aarch64 默认开客户端，种子显式关，这里断言没被默认带回来）。
for sym in CONFIG_PACKAGE_honk CONFIG_PACKAGE_luci-app-honk \
           CONFIG_PACKAGE_dae CONFIG_PACKAGE_daed CONFIG_PACKAGE_mihomo \
           CONFIG_PACKAGE_luci-app-passwall2_Iptables_Transparent_Proxy \
           CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_Client \
           CONFIG_PACKAGE_luci-app-passwall2_INCLUDE_Shadowsocks_Rust_Server \
           CONFIG_PACKAGE_vmlinux-btf \
           CONFIG_PACKAGE_shadowsocks-rust-sslocal \
           CONFIG_PACKAGE_shadowsocks-rust-ssserver; do
  if grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y must not be in a PassWall2 build; remove it from the config seed/defaults."
    fail=1
  fi
done

if grep -qE '^CONFIG_PACKAGE_shadowsocks-rust-[a-z]+=' .config; then
  echo "::error::a shadowsocks-rust package is selected; it pulls rust/host (run #3 world failure). SS nodes run on Xray/sing-box."
  grep -E '^CONFIG_PACKAGE_shadowsocks-rust-' .config || true
  fail=1
fi

# 冲突对三对，prepare 阶段断言（defconfig 不报错，rootfs 组装 apk 才爆）：
# firewall4/fw3（uci-firewall）、ip-full/ip-tiny（ip）、
# dnsmasq-full/dnsmasq（dnsmasq，PassWall2 nftables 模式要 full+nftset）。
grep -E '^(# )?CONFIG_PACKAGE_(firewall|firewall4|ip-full|ip-tiny|dnsmasq|dnsmasq-full)(=| is not set)' .config || true
for pair in "firewall4 firewall" "ip-full ip-tiny" "dnsmasq-full dnsmasq"; do
  set -- $pair
  if ! grep -qx "CONFIG_PACKAGE_$1=y" .config; then
    echo "::error::CONFIG_PACKAGE_$1=y missing after defconfig."
    fail=1
  fi
  if grep -qx "CONFIG_PACKAGE_$2=y" .config; then
    echo "::error::CONFIG_PACKAGE_$2=y selected alongside $1; both provide the same virtual package and apk rootfs assembly will fail at target/install."
    fail=1
  fi
done

[ "$fail" -eq 0 ] || exit 1

./scripts/diffconfig.sh > "$META_DIR/diffconfig.txt" || true
cp .config "$META_DIR/defconfig.config"
echo "prepare OK: zte_g7615 + zte_g7615v2 + PassWall2 (Xray + sing-box, nftables) + kernel BTF/vmlinux-btf-builtin selected, ccache enabled"
grep -E '^(CONFIG_TARGET_|CONFIG_DEVEL=|CONFIG_CCACHE=|CONFIG_PACKAGE_(luci-app-passwall2|xray-core|sing-box|chinadns-ng|dnsmasq-full)=)' .config
