#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

retry() {
  local attempt=1
  local max_attempts="${RETRY_MAX_ATTEMPTS:-3}"
  local delay_seconds="${RETRY_DELAY_SECONDS:-20}"

  while true; do
    "$@" && return 0
    if [ "$attempt" -ge "$max_attempts" ]; then
      echo "Command failed after ${max_attempts} attempts: $*" >&2
      return 1
    fi
    attempt=$((attempt + 1))
    echo "Command failed. Retry ${attempt}/${max_attempts} in ${delay_seconds}s: $*" >&2
    sleep "$delay_seconds"
  done
}

clone_into() {
  local repo_url="$1"
  local destination="$2"
  local ref="${3:-}"
  rm -rf "$destination"
  if [ -n "$ref" ]; then
    retry git clone --depth=1 --single-branch --branch "$ref" "$repo_url" "$destination"
  else
    retry git clone --depth=1 "$repo_url" "$destination"
  fi
}

# 修改默认IP & 固件名称 & 编译署名和时间 & 默认主题
sed -i 's/192.168.1.1/10.0.0.1/g' package/base-files/files/bin/config_generate
sed -i "s/hostname='.*'/hostname='Roc'/g" package/base-files/files/bin/config_generate
sed -i 's/luci-theme-bootstrap/luci-theme-aurora/g' feeds/luci/modules/luci-base/root/etc/config/luci
BUILD_TIME="$(date '+%Y-%m-%d %H:%M:%S')"
python3 - "$BUILD_TIME" << 'EOF'
import sys
from pathlib import Path

build_time = sys.argv[1]
status_js = Path("feeds/luci/modules/luci-mod-status/htdocs/luci-static/resources/view/status/include/10_system.js")
if status_js.is_file():
    content = status_js.read_text(encoding="utf-8")
    old_block = "_('Firmware Version'), (L.isObject(boardinfo.release) ? boardinfo.release.description + ' / ' : '') + (luciversion || ''),"
    new_block = (
        "_('Firmware Version'),\n"
        "\t\t\tE('span', {}, [\n"
        "\t\t\t\t(L.isObject(boardinfo.release)\n"
        "\t\t\t\t? boardinfo.release.description + ' / '\n"
        "\t\t\t\t: '') + (luciversion || '') + ' / ',\n"
        "\t\t\t\tE('a', {\n"
        "\t\t\t\t\thref: 'https://github.com/flacce/openwrt-ci-roc/releases',\n"
        "\t\t\t\t\ttarget: '_blank',\n"
        "\t\t\t\t\trel: 'noopener noreferrer'\n"
        f"\t\t\t\t}}, [ 'Built by Roc {build_time}' ])\n"
        "\t\t\t]),"
    )
    if old_block in content:
        status_js.write_text(content.replace(old_block, new_block, 1), encoding="utf-8")
EOF

# 移除过时或冲突的软件包
find ./feeds/luci/collections/ -type f -name "Makefile" -exec sed -i "/attendedsysupgrade/d" {} + 2>/dev/null || true

# 调整NSS驱动q6_region内存区域预留大小（ipq6018.dtsi默认预留85MB，ipq6018-512m.dtsi默认预留55MB，带WiFi必须至少预留54MB，以下分别是改成预留16MB、32MB、64MB和96MB）
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x01000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x02000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x04000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x06000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi

# 调节IPQ60XX的1.5GHz频率电压(从0.9375V提高到0.95V，过低可能导致不稳定，过高可能增加功耗和发热，具体数值需要根据实际情况调整)
if [ -f "target/linux/qualcommax/patches-6.12/0038-v6.16-arm64-dts-qcom-ipq6018-add-1.5GHz-CPU-Frequency.patch" ]; then
  sed -i 's/opp-microvolt = <937500>;/opp-microvolt = <950000>;/' target/linux/qualcommax/patches-6.12/0038-v6.16-arm64-dts-qcom-ipq6018-add-1.5GHz-CPU-Frequency.patch
fi

# 移除要替换的包（含 feeds 软链接，确保由 package/ 中的最新版本覆盖）
rm -rf \
  feeds/luci/themes/luci-theme-argon \
  feeds/luci/applications/luci-app-passwall \
  feeds/luci/applications/luci-app-passwall2 \
  feeds/luci/applications/luci-app-homeproxy \
  feeds/packages/net/sing-box \
  package/feeds/luci/luci-app-homeproxy \
  package/feeds/luci/luci-i18n-homeproxy-zh-cn \
  package/feeds/packages/sing-box \
  package/feeds/packages/sing-box-tiny

# Git稀疏克隆，只克隆指定目录到本地
function git_sparse_clone() {
  local branch="$1"
  local repo_url="$2"
  shift 2
  local repo_dir
  repo_dir="$(basename "$repo_url" .git)"
  rm -rf "$repo_dir"
  retry git clone --depth=1 -b "$branch" --single-branch --filter=blob:none --sparse "$repo_url" "$repo_dir"
  pushd "$repo_dir" >/dev/null || return 1
  retry git sparse-checkout set "$@"
  mv -f "$@" ../package/
  popd >/dev/null || return 1
  rm -rf "$repo_dir"
}

# 下载 MetaCubeX (Mihomo) 官方高精度 Sing-Box 规则集并预置到固件中
function download_metacubex_rulesets() {
  mkdir -p files/etc/homeproxy/resources
  echo "==> Downloading MetaCubeX high-precision rulesets (geoip-cn & geosite-cn)..."
  local geoip_url="https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cn.srs"
  local geosite_url="https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs"
  local fallback_geoip="https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/cn.srs"
  local fallback_geosite="https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/cn.srs"

  retry curl -fsSL --connect-timeout 15 -m 60 -o files/etc/homeproxy/resources/geoip_cn.srs "$geoip_url" || \
    retry curl -fsSL --connect-timeout 15 -m 60 -o files/etc/homeproxy/resources/geoip_cn.srs "$fallback_geoip" || true
  retry curl -fsSL --connect-timeout 15 -m 60 -o files/etc/homeproxy/resources/geosite_cn.srs "$geosite_url" || \
    retry curl -fsSL --connect-timeout 15 -m 60 -o files/etc/homeproxy/resources/geosite_cn.srs "$fallback_geosite" || true

  if [ -s files/etc/homeproxy/resources/geoip_cn.srs ] && [ -s files/etc/homeproxy/resources/geosite_cn.srs ]; then
    date +"%Y%m%d%H%M" > files/etc/homeproxy/resources/geoip_cn.ver
    date +"%Y%m%d%H%M" > files/etc/homeproxy/resources/geosite_cn.ver
    echo "==> MetaCubeX rulesets successfully deployed to /etc/homeproxy/resources/."
  fi
}

# 并行拉取第三方软件包及核心组件以提升效率
( download_metacubex_rulesets ) &
( clone_into https://github.com/EasyTier/luci-app-easytier package/luci-app-easytier ) &
( clone_into https://github.com/eamonxg/luci-theme-aurora package/luci-theme-aurora ) &
( clone_into https://github.com/eamonxg/luci-app-aurora-config package/luci-app-aurora-config ) &
( clone_into https://github.com/gdy666/luci-app-lucky package/luci-app-lucky ) &
( clone_into https://github.com/laipeng668/luci-app-gecoosac package/luci-app-gecoosac ) &
( clone_into https://github.com/NONGFAH/luci-app-athena-led package/luci-app-athena-led ) &

wait

# 导入仓库内置的定制版 luci-app-homeproxy 与同源 sing-box（含全部自定义分流与原生工具补丁）
rm -rf package/luci-app-homeproxy package/sing-box tmp/.packageinfo tmp/.config-package.in
cp -a "$REPO_ROOT/packages/luci-app-homeproxy" "$REPO_ROOT/packages/sing-box" package/
find package/luci-app-homeproxy package/sing-box -type f -exec touch {} +

# 同步 Lucky 核心到官方发布源（release.66666.host）最新正式版，避免上游 luci-app-lucky/GitHub 滞后导致固件降级
if [ -f package/luci-app-lucky/lucky/Makefile ]; then
  lucky_latest_ver="$(
    curl -fsSL --connect-timeout 10 -m 20 -H "Accept: application/json" https://release.66666.host/.lucky-browse.json 2>/dev/null \
      | jq -r '.[] | select(.is_dir == true) | .name | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' 2>/dev/null \
      | sed 's/^v//' \
      | sort -V \
      | tail -n 1 || true
  )"
  lucky_latest_ver="${lucky_latest_ver:-3.8.1}"
  lucky_current_ver="$(sed -n 's/^PKG_VERSION:=//p' package/luci-app-lucky/lucky/Makefile | head -n 1)"
  lucky_probe_url="https://release.66666.host/v${lucky_latest_ver}/${lucky_latest_ver}_lucky/lucky_${lucky_latest_ver}_Linux_arm64.tar.gz"

  if [ -n "$lucky_latest_ver" ] && [ "$(printf '%s\n%s\n' "${lucky_current_ver:-0}" "$lucky_latest_ver" | sort -V | tail -n 1)" = "$lucky_latest_ver" ] && [ "$lucky_latest_ver" != "$lucky_current_ver" ]; then
    if curl -fsSI --connect-timeout 10 -m 20 "$lucky_probe_url" >/dev/null 2>&1; then
      sed -i "s|^PKG_VERSION:=.*|PKG_VERSION:=${lucky_latest_ver}|" package/luci-app-lucky/lucky/Makefile
      sed -i "s|^PKG_SOURCE_URL:=.*|PKG_SOURCE_URL:=https://release.66666.host/v\$(PKG_VERSION)/\$(PKG_VERSION)_lucky|" package/luci-app-lucky/lucky/Makefile
      sed -i "s|^PKG_HASH:=.*|PKG_HASH:=skip|" package/luci-app-lucky/lucky/Makefile
      echo "==> Updated lucky core Makefile: ${lucky_current_ver:-unknown} -> ${lucky_latest_ver} (source: release.66666.host)"
    else
      echo "WARN: Lucky v${lucky_latest_ver} tarball unreachable at ${lucky_probe_url}; keeping Makefile version ${lucky_current_ver:-unknown}." >&2
    fi
  else
    echo "==> Lucky core Makefile already up to date (${lucky_current_ver:-unknown})."
  fi
fi

chmod +x package/luci-app-homeproxy/root/etc/init.d/homeproxy package/luci-app-homeproxy/root/etc/uci-defaults/* package/luci-app-homeproxy/root/etc/homeproxy/scripts/*.sh package/luci-app-homeproxy/root/etc/homeproxy/scripts/*.uc package/luci-app-homeproxy/root/usr/libexec/* package/sing-box/files/sing-box.init 2>/dev/null || true
chmod +x package/luci-app-athena-led/root/etc/init.d/athena_led package/luci-app-athena-led/root/usr/sbin/athena-led 2>/dev/null || true

