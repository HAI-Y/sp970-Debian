# sp970-debian-ci

MSM8916 随身 WiFi（SP970-B / V13 / HL6180W，handsome openstick）跑 **Debian 13 (trixie) arm64** 的
云端构建仓库。复刻 [antnesswcm/sp970-debian](https://github.com/antnesswcm/sp970-debian) 的流程，
把 debootstrap / 装包 / 打镜像搬到 GitHub Actions 上跑，产物直接 `fastboot flash` 进机。

**为什么要在云端构建**：构建机是 Windows，没有 WSL 发行版、没有 Docker、没有可用的 arm64 工具链，
本地跑不了 debootstrap。GitHub 的 `ubuntu-24.04-arm` 是原生 arm64 runner，不需要 qemu 模拟。

---

## 一、用法

1. 仓库 → **Actions** → 左侧 `build-sp970-debian` → **Run workflow**。
   matrix 同时构建 `bookworm`（Debian 12，作者验证过的版本，**先跑这个**）和
   `trixie`（Debian 13，目标版本，包名做了容错）。
2. 等 30-50 分钟，进 job 页面底部 **Artifacts** 下载（`sp970-debian-trixie.zip`）。
3. 解压得到 `boot.bin` / `rootfs.bin`，按第二节顺序刷进设备。

> 如果 job 一启动就失败、报找不到 runner：说明 `ubuntu-24.04-arm` 不可用
> （私有仓库或区域限制）。改用备选流水线 **build-sp970-debian-qemu** —— 跑 x86 + qemu，
> 慢 3-5 倍但一定能跑。

## 二、产物与刷机顺序

| 文件 | 内容 | 刷到 |
|---|---|---|
| `boot.bin` | 64 MiB ext2：`/vmlinuz`(pmOS 6.12.1) + `/dtbs/qcom/*.dtb` + `/extlinux/extlinux.conf` | `boot` 分区 |
| `rootfs.bin` | ext4（`resize2fs -M` 缩到最小）完整 Debian rootfs，sparse | rootfs 所在分区 |
| `rootfs.tgz` | 同一份 rootfs 的 tar 包，备查/离线用 | — |
| `build-<release>.log` | 全流程日志，失败先看这个 | — |

刷机顺序不可颠倒（A→B→C 三阶段，细节见本机 `tools/flash.sh`）：

```
A: stock fastboot → boot 分区换 lk2nd → 重启进 lk2nd fastboot
B: 刷 GPT + hyp/rpm/sbl1/tz + aboot(lk2nd) + 从本机备份回写 NV(modemst1/2, fsc, fsg)
C: 刷 boot.bin + rootfs.bin → 重启进 Debian
```

**两条铁律**：

- **`modem`(p1, 64 MiB) 与 `persist`(p24, 32 MiB) 分区不能动**。WiFi/4G 的固件
  （`mba.mbn`、`modem.*`、`wcnss.*`、`WCNSS_qcom_wlan_nv.bin`）不随镜像走，
  靠开机时 `msm-firmware-loader` 挂载这两个原厂分区并软链到 `/lib/firmware`。
  分区被破坏就得把原厂固件刷回，WiFi/4G 才能恢复。
- **`modemst1` / `modemst2` / `fsg` / `fsc` 一律从本机备份回写**，绝不用第三方包里的，
  否则 IMEI 与射频校准丢失不可恢复。

## 三、镜像里做了什么

`build-ci.sh` 顺序：

1. `git clone` 上游仓库 → 取 `configs/system/`（systemd 单元、USB gadget、SIM 激活、LED、NAT）、
   `scripts/msm-firmware-loader.sh`、`dtbs/`（三个 msm8916 dtb）。
2. `debootstrap` 目标 release（原生 arm64 直接装；x86 走 `--foreign` + qemu-aarch64-static）。
3. apt 源换清华镜像；装包分两组：必需包失败即中止，可选包失败只警告（trixie 有包名漂移）。
4. 装 pmOS `linux-postmarketos-qcom-msm8916` 6.12.1 内核 apk（`/boot/vmlinuz` + modules）。
5. 写 `extlinux.conf`：`root=PARTUUID=a7ab80e8-…`、`console=ttyMSM0,115200`，**不加 `earlycon`**。
6. 两级校验：内核 / extlinux / sp970 dtb / firmware-loader / udev 规则 / USB NCM 脚本
   缺一即中止；固件本体不在致命项里（由 loader 提供）。
7. 打 `boot.raw`(64 MiB ext2) + `rootfs.raw`(2 GiB ext4 → 缩容) → `img2simg` 成 sparse。

## 四、跟作者原版的差异

| 项 | 作者 | 这里 | 原因 |
|---|---|---|---|
| 构建环境 | Ubuntu 22.04 本地 | `ubuntu-24.04-arm` runner | 本机无 Linux；原生 arm64 无需 qemu |
| `configs/system/` | 仓库自带 | CI 里 `git clone` 上游取 | 只维护差异部分，上游一改自动跟上 |
| 固件 | `msm-firmware-loader` 从原厂分区取 | **同左**，仓库不存二进制 | 原厂固件有版权、26 MB+；分区在机器上 |
| `WCNSS_qcom_wlan_nv.bin` | 从 sp970-alpine 拉 | loader 从 `persist` 取 | 用的就是这台设备自己的射频校准 |
| 包安装 | 一条 `apt install` 全装 | 必需 + 可选分组 | trixie 包名漂移，不能一刀切 |
| `earlycon` | 有 | 去掉 | 本机无串口，UART 时钟未就绪时会死等 TX FIFO |

## 五、已知风险

1. **boot 分区 ext2 特性**：lk2nd 的 ext2 驱动不支持 extent / `metadata_csum`。
   若新版 e2fsprogs 默认开启，需要 `-O ^metadata_csum,^64bit`（当前脚本用 `mkfs.ext2 -q -F`，
   Debian 的默认是不开的）。
2. **无串口**：启动期诊断只能靠「ping 通 / USB 网卡起来没」，所以镜像默认开 USB NCM gadget
   （`192.168.5.1`）当唯一保底通道。
3. **lk2nd compatible**：本机设备是原厂 Android aboot，必须刷 lk2nd；启动后 extlinux.conf
   里的 `fdt` 会覆盖设备树，内核最终用 SP970 专属 DTB。
4. **trixie usrmerge**：脚本不硬编码 `/bin`，无影响。

## 六、要预置固件时

仓库默认不带固件。需要预置就把 `firmware/wcnss.tar.gz`、`firmware/modem.tar.gz`
（以及可选的 `WCNSS_qcom_wlan_nv.bin`）放进仓库根下 `firmware/`，
`build-ci.sh` 第 9 步会自动识别并预置；不放就走 loader，两条路都支持。

## 七、目录

```
.github/workflows/build.yml       # 主流水线（arm64 原生，matrix: bookworm/trixie）
.github/workflows/build-qemu.yml  # 备选流水线（x86 + qemu）
build-ci.sh                       # 主构建脚本，自包含，任意 Debian/Ubuntu 上 sudo 可跑
overlay/sp970-usb-ncm.sh          # USB NCM gadget fallback（上游缺时保底联网）
```

失败时先看 Artifacts 里的 `build-<release>.log`，`==> 步骤名` 能直接定位到第几步。

## 许可

构建脚本与配置沿用上游（MIT）。Debian 用户空间按 Debian 自身许可；
高通固件（`modem.*` / `wcnss.*`）版权归高通，不在本仓库分发。
