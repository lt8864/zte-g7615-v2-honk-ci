# ZTE G7615 ZWRT + honk/doona 云编译

把本目录内容放到一个**独立** GitHub 仓库根目录，手动运行
**Actions → Build ZTE G7615 ZWRT + honk/doona → Run workflow**。
不要合进 ZWRT 源码仓库：ZWRT 的 CI gate 禁止 `configs/*.defconfig` 等
非标准布局，独立 CI 仓库最干净，也不用改上游源码。

| 输入 | 默认值 | 说明 |
|---|---|---|
| `source_repo` / `source_ref` | `lt8864/ZWRT` / `next` | ZWRT 默认分支是 `next`，不是 `master`/`main` |
| `honk_repo` / `honk_ref` | `lt8864/openwrt-honk` / `main` | 只取其中的 `honk/`、`luci-app-honk/` 两个包目录 |
| `disable_flow_offload` | `true` | 首次开机关闭 NPU flow offload，见下 |

产物在该次 run 的 Artifacts：`zte-g7615-zwrt-honk-<sha>`
（sysupgrade + initramfs、manifest、`.config`、SHA256SUMS、BUILD-INFO），
另有可选 honk/luci-app-honk `.apk`。

## 深入排查后的关键事实

1. **机型与 target**：G7615 是 ZX279132 四核、512M/256M SPI-NAND、MT7916 Wi-Fi 6，
   profile `zte_g7615`，但 target/subtarget 仍是 **`zte/zx279133`**
   （ZX279133/ZX279132 共用），架构 `aarch64_cortex-a53`，内核 Linux 7.3。
   写 `CONFIG_TARGET_zte_zx279132...` 是错的，defconfig 会直接丢掉机型。
   不要拿 `zte_g7615a`（四核双光芯片）、`zte_g7615av5`（ZX279133 FTTR）、
   `zte_g7615v2`（ZX279133）代替，DTS 与分区都不同。
2. **适配状态是「测试中」**：G7615 采用 Syzygy 双 UBI 方案
   （12MiB kernel + 104MiB rootfs + 125MiB rootfs_data），
   原厂 U-Boot 只能 TFTP 跑 initramfs 内存版，刷入闪存需先刷现代 Syzygy U-Boot。
   `SUPPORTED_DEVICES` 只有 `zte,g7615/g7615-cu/g7615-ct`，
   故意排除 `zte,g7615-cmcc` 等原厂分区布局——在原厂系统里直接 sysupgrade 会被拒，
   这是防变砖设计，不要改掉。刷前完整备份原厂分区与校准数据。
3. **honk 不用自己编**：`openwrt-honk` 的包 Makefile 下载**预编译** honk-core
   （aarch64 tarball，SHA256 锁定）与 doona 资产 tarball，
   doona 由 `luci-app-honk` 装到 `/usr/share/doona`，核心 config 里
   `native_api.ui: '/usr/share/doona'`、监听 `127.0.0.1:9527`。
   所以不需要 Rust/zig/bpf-linker 工具链，这是省时间的最大一项；
   自己编核心只会更慢且容易与面板版本对不上。
4. **预编译资产的来源要看清**：当前 Makefile 的 `HONK_SOURCE_URL` 默认指向
   **`kenzok8/openwrt-honk` 的 Release**（tag `source-46124989576`，
   核心锁定 daeuniverse/honk `f7415d0` / v0.1.0-beta.7，doona 锁定
   Zakkaus/doona `776d7f2` 并打 OpenWrt 补丁），`lt8864/openwrt-honk`
   本身没有 Release。把 URL 改成 lt8864 会直接 404。
   若以后 lt8864 自己发 Release，必须同时改两个 Makefile 的
   `HONK_SOURCE_TAG`、资产名与 SHA256，`prepare.sh` 会断言两处 tag 一致。
5. **ZWRT 默认内核没有 BTF**：`target/linux/zte/zx279133/config-7.3` 里
   `CONFIG_DEBUG_INFO_BTF`、`CONFIG_FUNCTION_TRACER` 都是未启用，
   `CONFIG_NETFILTER_NETLINK_QUEUE` 也未启用（靠 kmod 依赖拉起）。
   honk 是 CO-RE eBPF，没 BTF 直接拒绝启动。种子 config 开
   `CONFIG_KERNEL_DEBUG_INFO_BTF=y`，`prepare.sh` 再给 kernel fragment
   补 BPF/BTF/ftrace 符号，内核 prepare 后 `verify-kernel.sh` 查生成结果，
   不对就提前停，不浪费整轮编译。外部 `vmlinux-btf` 包只匹配官方内核版本，
   对 ZWRT 7.3 自编译内核没用，不要指望它。
6. **NPU 硬件卸载与 honk 的冲突**：ZWRT 默认在 uci-defaults 里打开
   `firewall flow_offloading=1 + flow_offloading_hw=1`。
   硬件卸载的流可能绕过 CPU 上的 TC/eBPF，honk 规则可能不命中，
   表现为「代理时通时不通/直连泄漏」。默认 `disable_flow_offload=true`
   时 overlay 的 `99-honk-flow-offload`（序号在 ZWRT 的 98 之后）
   首次开机把卸载关掉，优先保证 honk 正确；想恢复 NPU 性能，
   在 LuCI 防火墙里重新打开后务必实测 honk 分流。
7. **bpffs 没人挂**：honk 的 `control.sh` 只检查 `/sys/fs/bpf` 是否挂了 bpffs，
   不负责挂载。overlay 带了 `files/etc/init.d/bpffs` 开机挂载，
   否则 honk 会报 `bpffs_not_mounted` 起不来。
8. **依赖与 defconfig 静默丢包**：honk 依赖 kmod-sched-bpf/veth/nft-queue、
   v2ray-geoip/geosite、sqlite3-cli、usign、coreutils-stat、ip-full 等，
   luci-app-honk 还依赖 ucode-mod-socket、cgi-io、curl。
   ZWRT 的 feeds 已锁定 commit（packages=immortalwrt、luci=fxfall/luci 等），
   不要改成浮动分支。`prepare.sh` 在 defconfig 后逐项断言，
   依赖缺失会在几分钟内报错，而不是编完发现没 honk。
   feed 里若也有 honk/luci-app-honk，脚本会删掉其符号链接防抢占。
9. **冲突代理**：honk 启动检查会拒绝与 dae/daed/mihomo/sing-box 同跑，
   种子 config 明确关掉它们，prepare 也断言。
10. **体积**：rootfs UBI 只有 104MiB，ZWRT 默认包已经很重
    （NPU、PON、Wi-Fi 固件、LuCI 主题等），再加 honk 核心 + geo 数据 + doona
    必须盯大小。workflow 会打印 sysupgrade 大小，超过 116MiB
    （12MiB kernel + 104MiB rootfs）就警告；真超了先瘦身
    （如去掉不需要的默认插件/主题），不要硬刷。
11. **缓存**：只缓存 `dl/`（含 honk/doona tarball）与 ccache，
    key 带 feeds 与 honk Makefile 的 hash；ccache key 带 run_id + restore-keys。
    不缓存 staging_dir。冷缓存预计 1–2.5 小时，命中后明显缩短。

## 刷完之后

- honk 默认不启用（`honk.main.enabled=0`、`initialized=0`）。
  先在 LuCI「服务 → Honk」初始化、跑系统检查，再填节点/订阅启动。
  Doona 只在服务运行且 API 就绪时开放，入口在 LuCI 面板内，
  核心 native API 只听 `127.0.0.1:9527`，不要改成 0.0.0.0 暴露到 WAN。
- 默认 config 已含分流骨架（国内直连、国外走 proxy 组、dnsmasq 放行防环），
  但没有节点时 fallback 到空 proxy 组会断网——先加节点再启用。
- 启用后验证：`ls /sys/kernel/btf/vmlinux`、`/proc/mounts` 里有 bpffs、
  `logread | grep -i honk` 无 BTF/NFQUEUE 报错、
  防火墙 flow_offloading 为 0（或已实测开启时分流仍正确）。
- G7615 在上游仍是测试状态，保留串口/TFTP 恢复路径与原厂备份再刷闪存版；
  先用 initramfs.itb 内存版验证网口/Wi-Fi/PON 与 honk，再刷 sysupgrade。
