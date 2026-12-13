#!/bin/bash
# =============================================================================
# sp970-debian CI 构建脚本
#   复刻 https://github.com/antnesswcm/sp970-debian 的构建流程
#   （debootstrap.sh + build_images.sh），改为在 GitHub Actions 上跑。
#
# 用法:  sudo bash build-ci.sh [bookworm|trixie]
#    bookworm = Debian 12（作者原样验证过的版本）
#   trixie   = Debian 13（本次目标，包名做容错处理）
#
# 产物: files/boot.bin  files/rootfs.bin  files/rootfs.tgz
# =============================================================================
set -o pipefail

REL="${1:-bookworm}"
case "$REL" in
  bookworm|trixie) ;;
  *) echo "!! 不支持的 release: $REL（可选 bookworm / trixie）"; exit 1 ;;
esac

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$HERE/work"
ROOTFS="$WORK/rootfs"
UP="$HERE/upstream"
FILES="$HERE/files"
OUT="$HERE/build-$REL.log"
MIRROR="${MIRROR:-http://deb.debian.org/debian}"
SECMIRROR="${SECMIRROR:-http://deb.debian.org/debian-security}"
HOST_NAME=openstick-debian
ARCH=arm64

: > "$OUT"
log() { echo -e "$*" | tee -a "$OUT"; }
die() { log "\n!! $*"; exit 1; }
step() { log "\n============================================================"; log "==> $*"; log "============================================================"; }

[ "$(id -u)" = 0 ] || die "需要 root：sudo bash build-ci.sh $REL"

step "0. 环境"
log "release   = $REL"
log "arch      = $(uname -m) / target $ARCH"
log "mirror    = $MIRROR"
log "work      = $WORK"

# ---- 干净的 chroot ----
rm -rf "$ROOTFS" "$WORK/boot.raw" "$WORK/rootfs.raw"
mkdir -p "$WORK" "$FILES"

# ---- 上游仓库（取 configs/system、scripts 与 docs） ----
if [ ! -d "$UP" ]; then
  step "1. 拉取上游仓库 antnesswcm/sp970-debian"
  git clone --depth 1 https://github.com/antnesswcm/sp970-debian.git "$UP" \
    || die "clone 上游失败"
fi
log "上游 configs 文件数: $(find "$UP/configs" -type f 2>/dev/null | wc -l)"
log "上游 scripts:  $(ls "$UP/scripts" 2>/dev/null | tr '\n' ' ')"

# =============================================================================
step "2. debootstrap $REL ($ARCH)"
NATIVE=0
[ "$(uname -m)" = "aarch64" ] && NATIVE=1

QEMU_CMD=""
if [ "$NATIVE" = "1" ]; then
  log "-- 原生 arm64，直接 debootstrap（无需 qemu / second-stage）"
  debootstrap --arch="$ARCH" --include=ca-certificates "$REL" "$ROOTFS" "$MIRROR" 2>&1 | tee -a "$OUT"
else
  log "-- 非 arm64 宿主，走 --foreign + qemu-aarch64-static"
  command -v qemu-aarch64-static >/dev/null || die "缺 qemu-aarch64-static"
  debootstrap --foreign --arch="$ARCH" "$REL" "$ROOTFS" "$MIRROR" 2>&1 | tee -a "$OUT"
  cp "$(command -v qemu-aarch64-static)" "$ROOTFS/usr/bin/"
  # 必须显式用 qemu 前缀：chroot 内 shebang 需要 binfmt，容器里常没注册
  QEMU_CMD="qemu-aarch64-static"
  chroot "$ROOTFS" $QEMU_CMD /debootstrap/debootstrap --second-stage 2>&1 | tee -a "$OUT"
fi
log "-- chroot 执行前缀: [${QEMU_CMD:-无}]"
[ -x "$ROOTFS/bin/bash" ] || [ -x "$ROOTFS/usr/bin/bash" ] || die "debootstrap 未产出 bash"
log "-- chroot 大小: $(du -sh "$ROOTFS" | cut -f1)"

# =============================================================================
step "3. apt 源（清华镜像）"
cat > "$ROOTFS/etc/apt/sources.list" <<EOF
deb http://mirrors.tuna.tsinghua.edu.cn/debian ${REL} main contrib non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian-security ${REL}-security main contrib non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian ${REL}-updates main contrib non-free-firmware
EOF
cp -f /etc/resolv.conf "$ROOTFS/etc/resolv.conf" 2>/dev/null || echo "nameserver 8.8.8.8" > "$ROOTFS/etc/resolv.conf"

# =============================================================================
step "4. 挂载伪文件系统"
mount -t proc proc "$ROOTFS/proc"
mount -t sysfs sys "$ROOTFS/sys"
mount --bind /dev "$ROOTFS/dev"
mount --bind /dev/pts "$ROOTFS/dev/pts"
mount --bind /run "$ROOTFS/run" 2>/dev/null || true
cleanup_mounts() {
  for a in run dev/pts dev sys proc; do umount "$ROOTFS/$a" 2>/dev/null || true; done
}
trap cleanup_mounts EXIT

# =============================================================================
step "5. 装包（复刻作者 setup.sh，trixie 容错）"
# 必需包：装不上直接失败
# 必须单行：这个变量会被内插进 `chroot ... bash -c "..."` 的字符串里，
# 一旦带换行，bash -c 会把包名当成独立命令执行（apt-get 收到 0 个包）。
PKGS_REQ="bridge-utils dnsmasq-base hostapd iptables libmbim-utils libqmi-utils locales modemmanager net-tools network-manager openssh-server python3 sudo systemd-timesyncd tar tzdata unzip wireguard-tools"
# 可选包：trixie 里可能改名/移除，装不上只警告
PKGS_OPT="libconfig9 libpcsclite1 pcscd netcat-traditional qrtr-tools rmtfs wpasupplicant"

chroot "$ROOTFS" $QEMU_CMD /bin/bash -c '
set -e
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true
echo "tzdata tzdata/Areas select Etc" | debconf-set-selections
echo "tzdata tzdata/Zones/Etc select UTC" | debconf-set-selections
echo "locales locales/default_environment_locale select en_US.UTF-8" | debconf-set-selections
echo "locales locales/locales_to_be_generated multiselect en_US.UTF-8 UTF-8" | debconf-set-selections
rm -f /etc/locale.gen
apt-get update -qq
' 2>&1 | tee -a "$OUT"

log "-- 必需包"
chroot "$ROOTFS" $QEMU_CMD /bin/bash -c "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $PKGS_REQ" 2>&1 | tee -a "$OUT" \
  || die "必需包安装失败（见 build-$REL.log）"

log "-- 可选包（失败只警告）"
for p in $PKGS_OPT; do
  if chroot "$ROOTFS" $QEMU_CMD /bin/bash -c "DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $p" >>"$OUT" 2>&1; then
    log "   ✅ $p"
  else
    log "   ⚠️  $p 装不上（跳过）"
  fi
done

chroot "$ROOTFS" $QEMU_CMD /bin/bash -c 'apt-get clean; rm -rf /var/lib/apt/lists/*'

# ---- 用户与权限（复刻作者） ----
chroot "$ROOTFS" $QEMU_CMD /bin/bash -c '
passwd -d root
echo "user:1::::/home/user:/bin/bash" | newusers
echo "user ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/user
chmod 0440 /etc/sudoers.d/user
' 2>&1 | tee -a "$OUT" || log "⚠️ 用户创建有警告（继续）"

# =============================================================================
step "6. 上游 configs / systemd 单元 / SP970 fix"
mkdir -p "$ROOTFS/etc/systemd/system" "$ROOTFS/usr/libexec" "$ROOTFS/usr/sbin"

# 6.1 SP970 fix 脚本（sim-activate / led / nat）
if ls "$UP/configs/system/sp970-"*.sh >/dev/null 2>&1; then
  mkdir -p "$ROOTFS/sp970-fix"
  cp "$UP/configs/system/sp970-"*.sh "$ROOTFS/sp970-fix/" 2>/dev/null
  cp "$UP/configs/system/sp970-"*.service "$ROOTFS/sp970-fix/" 2>/dev/null
  chroot "$ROOTFS" $QEMU_CMD /bin/bash -c '
for f in /sp970-fix/sp970-*.sh; do
  [ -e "$f" ] || continue
  install -m 0755 "$f" "/usr/libexec/$(basename "$f")"
done
for f in /sp970-fix/sp970-*.service; do
  [ -e "$f" ] || continue
  install -m 0644 "$f" "/etc/systemd/system/$(basename "$f")"
  systemctl enable "$(basename "$f")" || true
done
rm -rf /sp970-fix
' 2>&1 | tee -a "$OUT"
else
  log "⚠️ 上游缺 configs/system/sp970-*（SIM 激活 / LED / NAT 跳过）"
fi

# 6.2 顶层 .service 单元（-maxdepth 1，避开 target.wants 里的路径文本文件）
find "$UP/configs/system" -maxdepth 1 -name '*.service' -type f ! -name 'sp970-sim-activate.service' \
  -exec cp -a {} "$ROOTFS/etc/systemd/system/" \; 2>/dev/null || true

# 6.3 非 service 的系统配置
for f in "$UP"/configs/system/*; do
  [ -e "$f" ] || continue
  case "$f" in
    *.sh|*.service) continue ;;
    *target.wants) continue ;;
    *) cp -a "$f" "$ROOTFS/etc/systemd/system/" 2>/dev/null || true ;;
  esac
done

# 6.4 usb-gadget / msm-firmware-loader 开机自启（USB NCM 与 WiFi 的前提）
mkdir -p "$ROOTFS/etc/systemd/system/multi-user.target.wants"
for svc in usb-gadget.service msm-firmware-loader.service; do
  if [ -f "$ROOTFS/etc/systemd/system/$svc" ]; then
    ln -sf "/etc/systemd/system/$svc" "$ROOTFS/etc/systemd/system/multi-user.target.wants/$svc"
  else
    log "⚠️ 缺单元 $svc（上游未提供）"
  fi
done

# 6.5 运行期脚本（上游优先，缺失则用自带 fallback）
if [ -f "$UP/scripts/msm-firmware-loader.sh" ]; then
  install -m 0755 "$UP/scripts/msm-firmware-loader.sh" "$ROOTFS/usr/sbin/msm-firmware-loader.sh"
  log "-- msm-firmware-loader.sh ← 上游"
else
  log "⚠️  上游缺 msm-firmware-loader.sh（固件只能靠预置）"
fi
if [ -f "$UP/configs/system/sp970-usb-ncm.sh" ]; then
  install -m 0755 "$UP/configs/system/sp970-usb-ncm.sh" "$ROOTFS/usr/sbin/sp970-usb-ncm.sh"
  log "-- sp970-usb-ncm.sh ← 上游"
else
  install -m 0755 "$HERE/overlay/sp970-usb-ncm.sh" "$ROOTFS/usr/sbin/sp970-usb-ncm.sh"
  log "-- sp970-usb-ncm.sh ← 自带 fallback（上游未提供）"
fi

# 6.6 NetworkManager 连接配置（热点 / USB / LTE）
mkdir -p "$ROOTFS/etc/NetworkManager/system-connections"
cp -f "$UP"/configs/*.nmconnection "$ROOTFS/etc/NetworkManager/system-connections/" 2>/dev/null || true
# USB 网卡是唯一保底连接方式，上游没给就写一份（192.168.5.1 + shared）
if [ ! -f "$ROOTFS/etc/NetworkManager/system-connections/usb.nmconnection" ]; then
  cat > "$ROOTFS/etc/NetworkManager/system-connections/usb.nmconnection" <<'EOF'
[connection]
id=usb
uuid=5f970deb-0000-4000-8000-000000000001
type=ethernet
autoconnect=true
autoconnect-priority=100
interface-name=usb0

[ethernet]

[ipv4]
method=shared
address1=192.168.5.1/24

[ipv6]
method=ignore
EOF
  log "-- usb.nmconnection ← 自带 fallback（上游未提供）"
fi
chmod 0600 "$ROOTFS"/etc/NetworkManager/system-connections/* 2>/dev/null || true
if [ -f "$ROOTFS/etc/NetworkManager/NetworkManager.conf" ] && ! grep -q '^dns=dnsmasq' "$ROOTFS/etc/NetworkManager/NetworkManager.conf"; then
  sed -i '/\[main\]/a dns=dnsmasq' "$ROOTFS/etc/NetworkManager/NetworkManager.conf"
fi

# 6.7 udev：usb0 自动接管 + UDC 出现即建 NCM gadget
mkdir -p "$ROOTFS/etc/udev/rules.d"
cat > "$ROOTFS/etc/udev/rules.d/99-nm-usb0.rules" <<'EOF'
SUBSYSTEM=="net", ACTION=="add|change|move", ENV{DEVTYPE}=="gadget", ENV{NM_UNMANAGED}="0"
EOF
cat > "$ROOTFS/etc/udev/rules.d/10-udc.rules" <<'EOF'
ACTION=="add", SUBSYSTEM=="udc", RUN+="/sbin/modprobe libcomposite", RUN+="/usr/sbin/sp970-usb-ncm.sh"
EOF

# 6.8 首次启动把 rootfs 扩到整个分区
# 镜像为省传输量缩到最小（~1.6 GB），而 GPT 里 rootfs 分区有 13.9 GB，
# 不扩的话装个桌面就满了。resize2fs 支持在线扩容，跑一次就够。
cat > "$ROOTFS/etc/systemd/system/sp970-growfs.service" <<'EOF'
[Unit]
Description=Grow rootfs to partition size (first boot only)
ConditionPathExists=!/var/lib/sp970-growfs.done
After=local-fs.target
Before=multi-user.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'r=/dev/disk/by-partuuid/a7ab80e8-e9d1-e8cd-f157-93f69b1d141e; resize2fs "$r" && touch /var/lib/sp970-growfs.done'

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/sp970-growfs.service \
       "$ROOTFS/etc/systemd/system/multi-user.target.wants/sp970-growfs.service"

# =============================================================================
step "7. 内核 6.12.1（pmOS，与 sp970-alpine 同源）"
KVER=6.12.1-r2
KPATH=v25.12/aarch64/linux-postmarketos-qcom-msm8916-$KVER.apk
OK=0
for M in https://mirrors.aliyun.com/postmarketOS https://mirror.postmarketos.org/postmarketos; do
  log "-- 尝试 $M"
  if curl -fL --retry 2 --max-time 300 -o "$WORK/kernel.apk" "$M/$KPATH"; then
    OK=1; break
  fi
done
[ "$OK" = "1" ] || die "内核 apk 下载失败"
log "-- apk 大小: $(stat -c%s "$WORK/kernel.apk") 字节"
log "-- 内容预览:"; tar tzf "$WORK/kernel.apk" 2>/dev/null | head -8 | tee -a "$OUT"

# apk 是 tar.gz（带签名头）；-k 保留已有文件
tar xkzf "$WORK/kernel.apk" -C "$ROOTFS" --exclude=.PKGINFO --exclude=.SIGN* 2>&1 | tail -3 | tee -a "$OUT" \
  || die "内核解包失败"
[ -f "$ROOTFS/boot/vmlinuz" ] || die "解包后无 /boot/vmlinuz"
log "-- /boot/vmlinuz: $(stat -c%s "$ROOTFS/boot/vmlinuz") 字节"
log "-- 模块目录: $(ls "$ROOTFS/lib/modules" 2>/dev/null | tr '\n' ' ')"

# =============================================================================
step "8. extlinux + SP970 DTB"
mkdir -p "$ROOTFS/boot/extlinux" "$ROOTFS/boot/dtbs/qcom"
# DTB 来源优先级：本仓库 dtbs/ → 上游仓库 dtbs/ → pmOS 内核 apk 自带 dtbs
DTB_SRC=""
for d in "$HERE/dtbs" "$UP/dtbs" "$ROOTFS/boot/dtbs/qcom"; do
  if [ -f "$d/msm8916-handsome-openstick-sp970.dtb" ]; then DTB_SRC="$d"; break; fi
done
[ -n "$DTB_SRC" ] || die "找不到 msm8916-handsome-openstick-sp970.dtb"
[ "$DTB_SRC" = "$ROOTFS/boot/dtbs/qcom" ] || cp -f "$DTB_SRC"/*.dtb "$ROOTFS/boot/dtbs/qcom/"
log "-- dtb 来源: $DTB_SRC"
# 只保留需要的三个 dtb，其余（内核 apk 里可能有几百个）删掉省空间
find "$ROOTFS/boot/dtbs/qcom" -name '*.dtb' \
  ! -name 'msm8916-handsome-openstick-sp970.dtb' \
  ! -name 'msm8916-fy-mf800.dtb' ! -name 'msm8916-jz01-45-v33.dtb' -delete 2>/dev/null || true
cat > "$ROOTFS/boot/extlinux/extlinux.conf" <<'EOF'
linux /vmlinuz
fdt /dtbs/qcom/msm8916-handsome-openstick-sp970.dtb
append root=PARTUUID=a7ab80e8-e9d1-e8cd-f157-93f69b1d141e console=ttyMSM0,115200 no_framebuffer=true rw rootwait
EOF
log "-- extlinux.conf:"; cat "$ROOTFS/boot/extlinux/extlinux.conf" | tee -a "$OUT"
log "-- SP970 dtb: $(stat -c%s "$ROOTFS/boot/dtbs/qcom/msm8916-handsome-openstick-sp970.dtb") 字节"

# =============================================================================
step "9. 固件（优先运行期 loader，可选预置）"
# 设计要点（与上游一致）：固件不进仓库、不进镜像。
# 上游 msm-firmware-loader 在开机早期把 eMMC 上残留的原厂 modem / persist
# 分区挂到 tmpfs，把 mba.mbn、modem.*、wcnss.*、WCNSS_qcom_wlan_nv.bin
# 软链成 /lib/firmware 的自定义 search path —— 所以只要不动 modem/persist
# 分区，WiFi 与 4G 的固件天然就在机器上。
mkdir -p "$ROOTFS/lib/firmware/wlan/prima"

# 可选：若仓库里备了 tarball（本仓库默认没有，上传体积太大），就预置进镜像
n_pre=0
for t in wcnss modem; do
  [ -f "$HERE/firmware/$t.tar.gz" ] || continue
  mkdir -p "$WORK/fw/$t"
  tar xzf "$HERE/firmware/$t.tar.gz" -C "$WORK/fw/$t" --strip-components=1 || die "$t.tar.gz 解包失败"
  if [ "$t" = wcnss ]; then
    for f in "$WORK"/fw/wcnss/*; do
      [ -e "$f" ] || continue
      cp -f "$f" "$ROOTFS/lib/firmware/$(basename "$f" | tr 'A-Z' 'a-z')"
      n_pre=$((n_pre+1))
    done
  else
    cp -f "$WORK"/fw/modem/* "$ROOTFS/lib/firmware/" 2>/dev/null || true
    n_pre=$((n_pre+$(ls "$WORK/fw/modem" | wc -l)))
  fi
done
if [ -f "$HERE/firmware/WCNSS_qcom_wlan_nv.bin" ]; then
  cp -f "$HERE/firmware/WCNSS_qcom_wlan_nv.bin" "$ROOTFS/lib/firmware/wlan/prima/"
  log "-- WiFi NV 校准已预置（源：设备 persist 备份）"
fi
if [ "$n_pre" -gt 0 ]; then
  log "-- 预置固件 $n_pre 个（仓库内 tarball）"
else
  log "-- 未预置固件：全部由 msm-firmware-loader 从原厂 modem/persist 分区加载"
fi

# loader 本体必须就位（它是固件唯一来源，缺了 WiFi/4G 全废）
if [ -x "$ROOTFS/usr/sbin/msm-firmware-loader.sh" ]; then
  log "-- loader: ✅ /usr/sbin/msm-firmware-loader.sh"
else
  die "缺 msm-firmware-loader.sh（上游 scripts/ 未取到）"
fi

# =============================================================================
step "10. fstab / hostname / 清理"
cat > "$ROOTFS/etc/fstab" <<'EOF'
PARTUUID=80780b1d-0fe1-27d3-23e4-9244e62f8c46	/boot	ext2	defaults,noatime	0 2
EOF
echo "$HOST_NAME" > "$ROOTFS/etc/hostname"
grep -q "$HOST_NAME" "$ROOTFS/etc/hosts" || sed -i "/localhost/ s/$/ $HOST_NAME/" "$ROOTFS/etc/hosts"
: > "$ROOTFS/root/.bash_history"
rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"

# =============================================================================
step "11. 完整性校验"
# 分两级：
#   FATAL —— 缺了就开不了机 / 连不上，必须中止
#   WARN  —— 上游可能还没提交的 SP970 fix，缺了先能开机，后续补
errors=0
warns=0
fatal() {
  if [ -e "$ROOTFS/$1" ]; then log "  ✅ $1"
  else log "  ❌ $1 — MISSING（致命）"; errors=$((errors+1)); fi
}
warn() {
  if [ -e "$ROOTFS/$1" ]; then log "  ✅ $1"
  else log "  ⚠️  $1 — 缺失（不阻断）"; warns=$((warns+1)); fi
}

log "-- 致命项"
fatal boot/vmlinuz
fatal boot/extlinux/extlinux.conf
fatal boot/dtbs/qcom/msm8916-handsome-openstick-sp970.dtb
fatal usr/sbin/msm-firmware-loader.sh
fatal etc/systemd/system/msm-firmware-loader.service
fatal etc/udev/rules.d/10-udc.rules
fatal etc/udev/rules.d/99-nm-usb0.rules
fatal usr/sbin/sp970-usb-ncm.sh

log "-- 非致命项（固件走 loader / SP970 fix，缺失则后续补）"
warn lib/firmware/wcnss.mdt
warn lib/firmware/mba.mbn
warn lib/firmware/modem.mdt
warn lib/firmware/wlan/prima/WCNSS_qcom_wlan_nv.bin
warn usr/libexec/sp970-sim-activate.sh
warn usr/libexec/sp970-led.sh
warn usr/libexec/sp970-nat.sh
warn etc/systemd/system/usb-gadget.service

# systemd 单元：存在就必须是有效单元（防被裸路径文本覆盖）
for svc in usb-gadget.service msm-firmware-loader.service sp970-led.service sp970-nat.service sp970-sim-activate.service; do
  f="$ROOTFS/etc/systemd/system/$svc"
  [ -f "$f" ] || continue
  if head -1 "$f" | grep -q '^\[Unit\]'; then log "  ✅ $svc (valid unit)"
  else log "  ❌ $svc — 无效单元（不是 [Unit] 开头）"; errors=$((errors+1)); fi
done

# 可执行权限：存在就必须可执行
for f in usr/libexec/sp970-sim-activate.sh usr/libexec/sp970-led.sh usr/libexec/sp970-nat.sh \
         usr/sbin/sp970-usb-ncm.sh usr/sbin/msm-firmware-loader.sh; do
  [ -e "$ROOTFS/$f" ] || continue
  if [ -x "$ROOTFS/$f" ]; then log "  ✅ $f (exec)"
  else log "  ❌ $f — 不可执行"; errors=$((errors+1)); fi
done

[ "$warns" -gt 0 ] && log "\n⚠️  $warns 项非致命缺失（不影响开机/网络，后续补）"
[ "$errors" -eq 0 ] || die "完整性校验 $errors 项致命失败，中止（不出坏固件）"
log "✅ 完整性校验通过（致命项 0）"

# =============================================================================
step "12. 打包 boot / rootfs 镜像"
cleanup_mounts

log "-- rootfs.tgz"
tar czpf "$WORK/rootfs.tgz" -C "$ROOTFS" . 2>&1 | tail -2 | tee -a "$OUT"
log "   大小: $(du -h "$WORK/rootfs.tgz" | cut -f1)"
cp -f "$WORK/rootfs.tgz" "$FILES/rootfs.tgz"

log "-- boot.raw (64 MiB ext2，装 /boot)"
truncate -s 67108864 "$WORK/boot.raw"
mkfs.ext2 -q -F "$WORK/boot.raw"
mkdir -p "$WORK/mnt"
mount -o loop "$WORK/boot.raw" "$WORK/mnt" || die "boot.raw loop mount 失败（runner 不支持 loop？）"
tar xf "$WORK/rootfs.tgz" -C "$WORK/mnt" ./boot --strip-components=2 --exclude='./boot/linux.efi' \
  || { umount "$WORK/mnt" 2>/dev/null; die "boot 分区解包失败"; }
log "   boot 分区内容:"; ls -la "$WORK/mnt" | tee -a "$OUT"
sync
umount "$WORK/mnt"

log "-- rootfs.raw (2 GiB ext4，装 rootfs)"
truncate -s 2147483648 "$WORK/rootfs.raw"
mkfs.ext4 -q -F -L rootfs "$WORK/rootfs.raw"
mount -o loop "$WORK/rootfs.raw" "$WORK/mnt" || die "rootfs.raw loop mount 失败"
tar xpf "$WORK/rootfs.tgz" -C "$WORK/mnt" --exclude='./boot/*' --exclude='./dev/*'
sync
umount "$WORK/mnt"

log "-- 收缩到最小（快刷）"
e2fsck -fy "$WORK/rootfs.raw" >/dev/null 2>&1 || true
resize2fs -M "$WORK/rootfs.raw" 2>&1 | tail -2 | tee -a "$OUT"

log "-- 转 Android sparse"
img2simg "$WORK/boot.raw"   "$FILES/boot.bin"
img2simg "$WORK/rootfs.raw" "$FILES/rootfs.bin"

# =============================================================================
step "13. 产物"
for f in "$FILES"/boot.bin "$FILES"/rootfs.bin "$FILES"/rootfs.tgz; do
  [ -f "$f" ] && log "  $(stat -c%s "$f")  $(md5sum "$f" | cut -d' ' -f1)  $(basename "$f")"
done
log "\n✅ $REL 构建完成"
