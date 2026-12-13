#!/bin/sh
# sp970-usb-ncm.sh —— 建 USB NCM gadget（PC 侧 192.168.5.1 的通道）
# 幂等：已绑定 UDC 就直接返回。udev(10-udc.rules) 与 systemd 双触发。
# 这份是 fallback：上游 sp970-debian 若提供 configs/system/sp970-usb-ncm.sh 则优先用上游。

G=/sys/kernel/config/usb_gadget/g1

# 已经绑好就不动
if [ -d "$G" ] && [ -s "$G/UDC" ] && [ -n "$(cat "$G/UDC" 2>/dev/null)" ]; then
    exit 0
fi

modprobe libcomposite 2>/dev/null || true
[ -d /sys/class/udc ] || exit 0
UDC=$(ls /sys/class/udc 2>/dev/null | head -1)
[ -n "$UDC" ] || exit 0

mkdir -p "$G" 2>/dev/null || exit 0
cd "$G" || exit 0

echo 0x1d6b > idVendor
echo 0x0104 > idProduct
echo 0x0100 > bcdDevice
echo 0x0200 > bcdUSB

mkdir -p strings/0x409
echo "0123456789"            > strings/0x409/serialnumber
echo "SP970"                 > strings/0x409/manufacturer
echo "OpenStick Debian"      > strings/0x409/product

mkdir -p configs/c.1/strings/0x409
echo "NCM"                   > configs/c.1/strings/0x409/configuration
echo 250                     > configs/c.1/MaxPower

mkdir -p functions/ncm.usb0
ln -sf functions/ncm.usb0 configs/c.1/ 2>/dev/null || true

echo "$UDC" > UDC
