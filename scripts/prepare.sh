#!/usr/bin/env bash
# Prepare a ZWRT tree for ZTE G7615 + G7615V2 + honk/doona (openwrt-honk packages).
# Inputs (env): OPENWRT_DIR, HONK_PKGS_DIR, CONFIG_SEED, OVERLAY_DIR, META_DIR,
#               DISABLE_FLOW_OFFLOAD (true/false)
set -euo pipefail

: "${OPENWRT_DIR:?}" "${HONK_PKGS_DIR:?}" "${CONFIG_SEED:?}" "${OVERLAY_DIR:?}"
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
test -f "$HONK_PKGS_DIR/honk/Makefile"
test -f "$HONK_PKGS_DIR/luci-app-honk/Makefile"

# honk 核心与 doona 必须来自同一个 source tag，否则版本对不上、面板可能调不通核心。
tag_honk="$(grep -E '^HONK_SOURCE_TAG\?=' "$HONK_PKGS_DIR/honk/Makefile" | head -n1 | cut -d= -f2-)"
tag_luci="$(grep -E '^HONK_SOURCE_TAG\?=' "$HONK_PKGS_DIR/luci-app-honk/Makefile" | head -n1 | cut -d= -f2-)"
if [ -z "$tag_honk" ] || [ "$tag_honk" != "$tag_luci" ]; then
  echo "::error::HONK_SOURCE_TAG mismatch: honk='$tag_honk' luci-app-honk='$tag_luci'"
  exit 1
fi
echo "honk/doona source tag: $tag_honk"
# 提醒来源：当前 Makefile 默认从 kenzok8/openwrt-honk 的 Release 下载预编译核心与 doona，
# lt8864/openwrt-honk 本身没有 Release。改成 lt8864 的 URL 会 404，不要乱改。
grep -E '^(HONK_SOURCE_URL|PKG_SOURCE_URL|CORE_COMMIT)' \
  "$HONK_PKGS_DIR/honk/Makefile" "$HONK_PKGS_DIR/luci-app-honk/Makefile" || true

# --- 2. Feeds (ZWRT feeds.conf.default 已锁定 commit，不要改成浮动分支) ---
./scripts/feeds update -a
./scripts/feeds install -a

# feed 里若也有 honk/luci-app-honk，删符号链接，避免选到 feed 版而非注入版。
for name in honk luci-app-honk; do
  find package/feeds -maxdepth 2 -name "$name" -type l -delete 2>/dev/null || true
done

# --- 3. Inject packages ---
# 只注入 honk + luci-app-honk 两个包目录。doona 资产由 luci-app-honk 的
# Makefile 下载 tarball 并装到 /usr/share/doona，不是独立包，也不是核心内嵌 UI。
mkdir -p package
for name in honk luci-app-honk; do
  rm -rf "package/$name"
  cp -a "$HONK_PKGS_DIR/$name" "package/$name"
done

# --- 4. Kernel fragment: ZWRT 默认 config-7.3 没有 DEBUG_INFO_BTF/FUNCTION_TRACER ---
# honk 是 CO-RE eBPF，没有 BTF 直接起不来。种子 config 的 CONFIG_KERNEL_* 与
# 这里的 fragment 双写，kernel prepare 后再由 verify-kernel.sh 查生成结果。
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
  echo "::warning::No target/linux/zte/**/config-* found; verify-kernel.sh will check the result."
else
  for f in "${kernel_configs[@]}"; do
    [ -f "$f" ] || continue
    echo "kernel fragment: $f"
    for sym in CONFIG_BPF CONFIG_BPF_SYSCALL CONFIG_BPF_JIT CONFIG_CGROUP_BPF \
               CONFIG_NET_SCHED CONFIG_NET_CLS_ACT CONFIG_NET_INGRESS \
               CONFIG_NET_EGRESS CONFIG_NET_NS CONFIG_BPF_EVENTS \
               CONFIG_DEBUG_INFO CONFIG_DEBUG_INFO_BTF \
               CONFIG_FUNCTION_TRACER CONFIG_DYNAMIC_FTRACE; do
      set_kernel_symbol "$f" "$sym" y
    done
    set_kernel_symbol "$f" CONFIG_DEBUG_INFO_REDUCED n
  done
  # 提前暴露 fragment 没改到的问题，别等 toolchain 编完才在 verify 阶段发现。
  echo "kernel fragment BPF/BTF symbols after edit:"
  grep -H -E '^CONFIG_(DEBUG_INFO|DEBUG_INFO_BTF|FUNCTION_TRACER|DYNAMIC_FTRACE|BPF|BPF_SYSCALL|BPF_JIT|CGROUP_BPF)=' \
    "${kernel_configs[@]}" || true
  if ! grep -qsx 'CONFIG_DEBUG_INFO_BTF=y' "${kernel_configs[@]}"; then
    echo "::error::CONFIG_DEBUG_INFO_BTF=y not present in any zte kernel fragment after edit"
    exit 1
  fi
fi

# --- 5. Files overlay: bpffs 开机挂载 + (可选) 关闭 flow offload ---
mkdir -p files
cp -a "$OVERLAY_DIR/." files/
chmod +x files/etc/init.d/bpffs 2>/dev/null || true
if [ "${DISABLE_FLOW_OFFLOAD:-true}" = "true" ]; then
  chmod +x files/etc/uci-defaults/99-honk-flow-offload 2>/dev/null || true
  echo "overlay: bpffs init + disable flow_offloading on first boot"
else
  rm -f files/etc/uci-defaults/99-honk-flow-offload
  echo "overlay: bpffs init only; flow offloading left at ZWRT default (test honk carefully)"
fi

# --- 6. Config seed + defconfig + assertions ---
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
  CONFIG_PACKAGE_honk \
  CONFIG_PACKAGE_luci-app-honk \
  CONFIG_PACKAGE_kmod-sched-core \
  CONFIG_PACKAGE_kmod-sched-bpf \
  CONFIG_PACKAGE_kmod-veth \
  CONFIG_PACKAGE_kmod-nft-queue \
  CONFIG_PACKAGE_v2ray-geoip \
  CONFIG_PACKAGE_v2ray-geosite \
  CONFIG_PACKAGE_ucode-mod-socket \
  CONFIG_PACKAGE_ip-full \
  CONFIG_KERNEL_DEBUG_INFO_BTF
do
  if ! grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y was dropped by defconfig (unmet dependency or wrong feed/profile)."
    grep -E "^#? ?${sym}(=| is not set)" .config || true
    fail=1
  fi
done

# honk 的 control.sh 会拒绝与 dae/daed/mihomo/sing-box 等冲突进程同跑；
# 固件里就不该默认带它们。
for sym in CONFIG_PACKAGE_dae CONFIG_PACKAGE_daed \
           CONFIG_PACKAGE_mihomo CONFIG_PACKAGE_sing-box; do
  if grep -qx "${sym}=y" .config; then
    echo "::error::${sym}=y conflicts with honk; remove it from the config seed/defaults."
    fail=1
  fi
done

# run #1 教训：firewall(fw3) 与 firewall4 同时 =y 时，defconfig 不报错，
# 要等 target/linux install 组装 rootfs 时 apk 才因 uci-firewall 冲突失败，
# 白烧近 2 小时。必须在 prepare 阶段就断言：只要 firewall4，不要 fw3。
grep -E '^(# )?CONFIG_(PACKAGE_firewall|PACKAGE_firewall4|DEFAULT_firewall|DEFAULT_firewall4)(=| is not set)' .config || true
if ! grep -qx 'CONFIG_PACKAGE_firewall4=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall4=y missing after defconfig."
  fail=1
fi
if grep -qx 'CONFIG_PACKAGE_firewall=y' .config; then
  echo "::error::CONFIG_PACKAGE_firewall=y (fw3) selected alongside firewall4; both provide uci-firewall and apk rootfs assembly will fail at target/install."
  fail=1
fi

[ "$fail" -eq 0 ] || exit 1

./scripts/diffconfig.sh > "$META_DIR/diffconfig.txt" || true
cp .config "$META_DIR/defconfig.config"
echo "prepare OK: zte_g7615 + zte_g7615v2 + honk/luci-app-honk selected, BTF+ccache enabled"
grep -E '^(CONFIG_TARGET_|CONFIG_DEVEL=|CONFIG_CCACHE=|CONFIG_PACKAGE_(honk|luci-app-honk)=|CONFIG_KERNEL_DEBUG_INFO_BTF=)' .config
