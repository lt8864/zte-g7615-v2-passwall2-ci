# ZTE G7615 + G7615V2 ZWRT + PassWall2 云编译

独立 CI 仓库脚手架：把本目录内容放到仓库根目录，手动 Run workflow。
单 job、multi-profile + per-device rootfs 双编。内核开 BTF（为 NaiLink/dae），
且已去掉 SS-Rust 客户端以避开 Rust host 工具链（run #3 教训，见下），
冷缓存预计比 honk-inbound 版短（toolchain + Go 双内核为主）。

## 默认输入

- `source_repo=lt8864/ZWRT`，`source_ref=next`（2026-12-26 核实 HEAD `f12059ad`）
- `passwall2_repo=Openwrt-Passwall/openwrt-passwall2`，`passwall2_ref=main`
  （核实 `4764c7d`，luci-app-passwall2 26.12.1）
- `passwall_packages_repo=Openwrt-Passwall/openwrt-passwall-packages`，
  `passwall_packages_ref=main`（核实 `2aa6a1d`，xray-core 26.12.22、
  sing-box 1.14.11）
- `disable_flow_offload=true`

## 集成方式

- ZWRT feeds（immortalwrt packages / fxfall luci / routing / telephony，
  feeds.conf.default 已锁定 commit）无 kenzok8；注入前删除 feed 中同名
  符号链接，PassWall2 本体与依赖以注入版为准，避免 feed 版遮蔽。
- 注入到 `package/passwall2/`：luci-app-passwall2 + chinadns-ng、geoview、
  shadowsocksr-libev、simple-obfs、sing-box、tcping、v2ray-geodata、
  v2ray-plugin、xray-core。haproxy、lyaml 由 feeds 提供，prepare 阶段
  断言存在，缺了 fail-fast。shadowsocks-rust 不注入（见下）。
- 双内核：`Basic_Core_All`（Makefile choice 符号，不是 INCLUDE_Xray/SingBox）
  = Xray + sing-box。可选组件按上游 aarch64 默认显式写死：Haproxy、
  SSR 客户端、Simple-Obfs、V2ray-Plugin；Server 组件不进。
- SS-Rust 客户端关掉（run #3 教训）：内核/双内核/PassWall2 本体全编过后，
  world 2 分钟倒在 `package/feeds/packages/rust [host] failed to build`。
  唯一拉 rust/host 的是 shadowsocks-rust（INCLUDE_Shadowsocks_Rust_Client
  上游 aarch64 默认 y，select shadowsocks-rust-sslocal，其 Makefile
  `PKG_BUILD_DEPENDS+=rust/host`）。SS 协议 Xray/sing-box 本身支持，
  去掉不丢节点类型，省 Rust host 编译时间与体积；种子显式 not set，
  prepare 断言 INCLUDE_Shadowsocks_Rust_* 与 shadowsocks-rust-* 未选中，
  manifest 亦断言无 shadowsocks-rust-sslocal。
- 透明代理 nftables 模式：select chinadns-ng + dnsmasq-full（nftset）+
  kmod-nft-tproxy/socket。冲突对三对显式取舍并 prepare 断言：
  firewall4/fw3、ip-full/ip-tiny、dnsmasq-full/dnsmasq。
- 不带 honk/daed/mihomo（prepare + manifest 双重断言）；内核 `DEBUG_INFO_BTF=y` + `vmlinux-btf-builtin` + bpffs 开机挂载，NaiLink/dae 可直接用；另产 detached `vmlinux-btf` apk artifact（锁本次内核 vermagic，旧版固件装不上、需刷新版），
  不改内核 fragment。flow offload 首启默认关（NPU 硬件卸载可能绕过
  nftables tproxy 导致分流失效）。
- 先 `make target/linux/compile` 编内核，再单独编 xray-core +
  sing-box + luci-app-passwall2 fail-fast，最后 world；固件先上传、
  后做 manifest verify；失败上传 logs + defconfig。内核必须在双内核
  之前（run #2 教训）：sing-box 依赖链拉起 kmod 包
  （gpio-button-hotplug），需要 linux `.config`，内核没编直接
  No rule to make target；`target/linux/prepare` 不生成 `.config`。
- Go 版本（run #1 教训）：xray-core 26.12.22 的 go.mod 要求 go >= 1.27，
  sing-box 1.14.11 要求 1.26；ZWRT 锁定 feed 的 `GO_DEFAULT_VERSION=1.26`
  但已带 golang1.27 包，prepare 把默认值切到 feed 最高 golang1.x 并断言
  >= 1.27（immortalwrt packages master 已同样切到 1.27），不降级内核、
  只编一份 host Go。
- ccache/dl 缓存（run #3 核查）：ccache 本身在工作（CONFIG_DEVEL+
  CONFIG_CCACHE 断言通过，step21 实测 openwrt/.ccache 790M），但
  run #1-#3 restore 每轮 miss——save 存 [.ccache, dl] 合并路径、
  restore 只取单路径，actions/cache 版本（路径 hash）不一致。
  已拆成 ccache/dl 各自 save/restore 且 path 逐字相同；free-disk 步
  打印 ccache -s 留证。缓存按仓库隔离，不与 honk 版共享。
- toolchain 缓存（Silva 要求）：staging host/hostpkg/toolchain-* +
  build_dir host/hostpkg/toolchain-*（含 stamp/.built）整存，key 绑
  源码 SHA + Go 版本（config/prepare 断言改动不进 key，否则改断言
  就冷编；restore-keys 只放宽同 SHA+Go 前缀兼容旧 key）；命中后
  verify（gcc 能跑、host Go 版本一致、tools stamp
  存在，tc_stamp 只诊断不硬卡——kdae 版曾因此每轮回退）通过才跳过
  tools/toolchain 步，失败丢弃回退冷编。toolchain 步顺带预编
  golang/host 进 hostpkg。加缓存的这轮只保存、下一轮才命中省约
  36 分钟；缓存约 1.5–2.5GB，注意与 dl/ccache 的 10GB 上限挤兑。

## 体积估算与 G7615 104MiB 风险

- 参考实测：honk 预编译双编版 G7615 sysupgrade 41M（含 honk+doona）；
  去掉 honk 后底包约 28–32M。PassWall2 本体约 0.3M，大头是双内核
  （xray/sing-box Go 二进制）+ geo 数据 + 可选组件，squashfs 压缩后
  预计净增约 25–38M。
- 预计 sysupgrade：**约 55–70M**（双机相近）。G7615 Syzygy 布局是
  12MiB kernel + **104MiB rootfs UBI**，rootfs squashfs 预计约 45–60M，
  距 104MiB 上限有较大余量，**超限风险低**；workflow 收集步会打印每台
  sysupgrade/initramfs 的 MiB，G7615 sysupgrade 超 116MiB 时发 warning。
- 若将来加组件导致逼近上限，优先砍 sing-box 改 Xray 单内核
  （`Basic_Core_Xray`，约省 12–18M），或关 SSR/V2ray-Plugin（SS-Rust 已关）。

## 刷机警告

- **两台固件不能混刷**：G7615（ZX279132，镜像前缀 `zwrt-zte-zx279132-zte_g7615-`）
  是 Syzygy 双 UBI，需先装 Syzygy U-Boot 并 TFTP initramfs 验证；
  G7615V2（ZX279133，前缀 `zwrt-zte-zx279133-zte_g7615v2-`）是共享动态 UBI。
- 刷完先在 LuCI「服务 → PassWall 2」配节点/订阅再启用透明代理；
  不要与 honk/daed 同时启用分流（本固件不带它们）。
- flow offload 首启默认关闭；想恢复 NPU 卸载先实测分流是否仍命中。
