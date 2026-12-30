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

# 移除上游 default-settings 对 dnsmasq 日志的屏蔽，并添加开机/ifup 阶段 DHCP 漏配自动兜底
for ds_file in package/emortal/default-settings/files/99-default-settings package/lean/default-settings/files/zzz-default-settings; do
  [ -f "$ds_file" ] && sed -i '/log-facility/d' "$ds_file"
done

mkdir -p \
  package/base-files/files/usr/libexec \
  package/base-files/files/etc/hotplug.d/iface \
  package/base-files/files/etc/init.d \
  package/base-files/files/etc/sysctl.d \
  package/base-files/files/etc/uci-defaults

cat << 'EOF' > package/base-files/files/usr/libexec/dnsmasq-dhcp-guard
#!/bin/sh
# Ensure dnsmasq regenerates dhcp-range if procd missed the boot interface trigger.
TARGET_IFACE="$1"

[ -x /etc/init.d/dnsmasq ] || exit 0
/etc/init.d/dnsmasq running >/dev/null 2>&1 || exit 0

. /lib/functions.sh
. /lib/functions/network.sh

has_dhcp_range() {
	local netid="$1" conf found=0
	for conf in /var/etc/dnsmasq.conf.*; do
		[ -f "$conf" ] || continue
		found=1
		if grep -Eq "^dhcp-range=([^,]*,)*set:${netid}," "$conf" 2>/dev/null; then
			return 0
		fi
	done
	[ "$found" -eq 0 ] && return 0
	return 1
}

needs_reload=0

check_dhcp_section() {
	local cfg="$1" iface netid ignore dhcpv4 proto subnet
	[ "$needs_reload" -eq 0 ] || return 0
	config_get iface "$cfg" interface
	[ -n "$iface" ] || return 0
	[ -z "$TARGET_IFACE" ] || [ "$iface" = "$TARGET_IFACE" ] || return 0
	config_get_bool ignore "$cfg" ignore 0
	[ "$ignore" -eq 0 ] || return 0
	config_get dhcpv4 "$cfg" dhcpv4
	[ "$dhcpv4" != "disabled" ] || return 0
	network_get_protocol proto "$iface" || return 0
	[ "$proto" = "static" ] || return 0
	network_get_subnet subnet "$iface" || return 0
	network_is_up "$iface" || return 0
	config_get netid "$cfg" networkid "$iface"
	if ! has_dhcp_range "$netid"; then
		needs_reload=1
	fi
}

config_load dhcp
config_get maindhcp odhcpd maindhcp 0
[ "${maindhcp:-0}" -gt 0 ] && exit 0
config_foreach check_dhcp_section dhcp

if [ "$needs_reload" -eq 1 ]; then
	logger -t dnsmasq-dhcp-guard "Missing dhcp-range for active interface${TARGET_IFACE:+ $TARGET_IFACE}, reloading dnsmasq."
	/etc/init.d/dnsmasq reload
fi
EOF

cat << 'EOF' > package/base-files/files/etc/hotplug.d/iface/30-dnsmasq-dhcp
#!/bin/sh
[ "$ACTION" = "ifup" ] || exit 0
[ -n "$INTERFACE" ] || exit 0
[ -x /usr/libexec/dnsmasq-dhcp-guard ] && exec /usr/libexec/dnsmasq-dhcp-guard "$INTERFACE"
EOF

cat << 'EOF' > package/base-files/files/etc/init.d/dnsmasq-dhcp-guard
#!/bin/sh /etc/rc.common

START=99

boot() {
	[ -x /usr/libexec/dnsmasq-dhcp-guard ] && /usr/libexec/dnsmasq-dhcp-guard
}
EOF

cat << 'EOF' > package/base-files/files/etc/uci-defaults/99-roc-dnsmasq-fix
#!/bin/sh
if [ -f /etc/dnsmasq.conf ]; then
	sed -i '/^log-facility=\/dev\/null$/d' /etc/dnsmasq.conf
fi
if [ -x /etc/init.d/dnsmasq-dhcp-guard ]; then
	/etc/init.d/dnsmasq-dhcp-guard enabled || /etc/init.d/dnsmasq-dhcp-guard enable
fi
exit 0
EOF

# 固化 TCP 缓冲、慢启动与 BBR 拥塞控制参数
cat << 'EOF' > package/base-files/files/etc/sysctl.d/99-roc-tcp-tuning.conf
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 8388608
net.core.wmem_max = 8388608
net.ipv4.tcp_rmem = 4096 262144 8388608
net.ipv4.tcp_wmem = 4096 65536 8388608
net.ipv4.tcp_slow_start_after_idle = 0
EOF

# 调整NSS驱动q6_region内存区域预留大小（ipq6018.dtsi默认预留85MB，ipq6018-512m.dtsi默认预留55MB，带WiFi必须至少预留54MB，以下分别是改成预留16MB、32MB、64MB和96MB）
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x01000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x02000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x04000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi
# sed -i 's/reg = <0x0 0x4ab00000 0x0 0x[0-9a-f]\+>/reg = <0x0 0x4ab00000 0x0 0x06000000>/' target/linux/qualcommax/files/arch/arm64/boot/dts/qcom/ipq6018-512m.dtsi

# 调节IPQ60XX的1.5GHz频率电压(从0.9375V提高到0.95V，兼容6.12补丁与6.18+主线DTS)
shopt -s nullglob
for patch_dir in target/linux/qualcommax/patches-*; do
  [ -d "$patch_dir" ] || continue
  matched_opp_patch=0
  for opp_patch in "$patch_dir"/*ipq6018*1.5GHz*.patch; do
    sed -i 's/opp-microvolt = <937500>;/opp-microvolt = <950000>;/' "$opp_patch"
    matched_opp_patch=1
  done
  if [ "$matched_opp_patch" -eq 0 ]; then
    cat << 'EOF' > "$patch_dir/0999-arm64-dts-qcom-ipq6018-bump-1.5ghz-voltage.patch"
--- a/arch/arm64/boot/dts/qcom/ipq6018.dtsi
+++ b/arch/arm64/boot/dts/qcom/ipq6018.dtsi
@@ -138,7 +138,7 @@
 
 		opp-1512000000 {
 			opp-hz = /bits/ 64 <1512000000>;
-			opp-microvolt = <937500>;
+			opp-microvolt = <950000>;
 			opp-supported-hw = <0x2>;
 			clock-latency-ns = <200000>;
 		};
EOF
  fi
done
shopt -u nullglob

# 移除要替换的包（含 feeds 软链接，确保由 package/ 中的最新版本覆盖）
rm -rf \
  feeds/luci/themes/luci-theme-argon \
  feeds/luci/themes/luci-theme-aurora \
  feeds/luci/applications/luci-app-aurora-config \
  feeds/luci/applications/luci-app-passwall \
  feeds/luci/applications/luci-app-passwall2 \
  feeds/luci/applications/luci-app-homeproxy \
  feeds/luci/applications/luci-app-lucky \
  feeds/luci/applications/luci-app-easytier \
  feeds/luci/applications/luci-app-athena-led \
  feeds/packages/net/sing-box \
  feeds/packages/net/lucky \
  feeds/packages/net/easytier \
  package/feeds/luci/luci-theme-argon \
  package/feeds/luci/luci-theme-aurora \
  package/feeds/luci/luci-app-aurora-config \
  package/feeds/luci/luci-app-passwall* \
  package/feeds/luci/luci-app-homeproxy \
  package/feeds/luci/luci-i18n-homeproxy-* \
  package/feeds/luci/luci-app-lucky \
  package/feeds/luci/luci-i18n-lucky-* \
  package/feeds/luci/luci-app-easytier \
  package/feeds/luci/luci-i18n-easytier-* \
  package/feeds/luci/luci-app-athena-led \
  package/feeds/luci/luci-i18n-athena-led-* \
  package/feeds/packages/sing-box* \
  package/feeds/packages/lucky \
  package/feeds/packages/easytier*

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

# 下载 MetaCubeX (Mihomo) 官方高精度 Sing-Box 规则集到临时暂存目录
function download_metacubex_rulesets() {
  local stage_dir="$1"
  echo "==> Downloading MetaCubeX high-precision rulesets (geoip-cn & geosite-cn)..."
  local ruleset_ver=""
  local atom_feed=""
  if atom_feed="$(curl -fsSL --connect-timeout 10 -m 20 "https://github.com/MetaCubeX/meta-rules-dat/commits/sing.atom" 2>/dev/null)"; then
    ruleset_ver="$(printf '%s\n' "$atom_feed" | awk -F '[<>]' '/<updated>/ { ver = $3; gsub(/[-:TZ]/, "", ver); print ver; exit }' || true)"
  fi
  if ! printf '%s\n' "$ruleset_ver" | grep -Eq '^[0-9]{14}$'; then
    ruleset_ver="$(date -u +"%Y%m%d%H%M%S")"
  fi
  printf '%s\n' "$ruleset_ver" > "$stage_dir/ruleset.ver"

  local res primary_url fallback_url tmp
  for res in geoip_cn geosite_cn; do
    case "$res" in
      geoip_cn)
        primary_url="https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cn.srs"
        fallback_url="https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/cn.srs"
        ;;
      geosite_cn)
        primary_url="https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs"
        fallback_url="https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/cn.srs"
        ;;
    esac
    tmp="$stage_dir/${res}.srs.tmp"
    rm -f "$tmp"
    retry curl -fsSL --connect-timeout 15 -m 60 -o "$tmp" "$primary_url" || \
      retry curl -fsSL --connect-timeout 15 -m 60 -o "$tmp" "$fallback_url" || true
    if [ -s "$tmp" ] && [ "$(wc -c < "$tmp")" -gt 1024 ]; then
      mv -f "$tmp" "$stage_dir/${res}.srs"
    else
      rm -f "$tmp"
    fi
  done
}

RULESET_STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$RULESET_STAGE_DIR"' EXIT

# 并行拉取第三方软件包及核心组件以提升效率
( download_metacubex_rulesets "$RULESET_STAGE_DIR" ) &
( clone_into https://github.com/EasyTier/luci-app-easytier package/luci-app-easytier ) &
( clone_into https://github.com/eamonxg/luci-theme-aurora package/luci-theme-aurora ) &
( clone_into https://github.com/eamonxg/luci-app-aurora-config package/luci-app-aurora-config ) &
( clone_into https://github.com/gdy666/luci-app-lucky package/luci-app-lucky ) &
( clone_into https://github.com/NONGFAH/luci-app-athena-led package/luci-app-athena-led ) &

wait

# 导入仓库内置的定制版 luci-app-homeproxy 与同源 sing-box（含全部自定义分流与原生工具补丁）
rm -rf package/luci-app-homeproxy package/sing-box tmp/.packageinfo tmp/.config-package.in
cp -a "$REPO_ROOT/packages/luci-app-homeproxy" "$REPO_ROOT/packages/sing-box" package/
for res in geoip_cn geosite_cn; do
  if [ -s "$RULESET_STAGE_DIR/${res}.srs" ]; then
    mv -f "$RULESET_STAGE_DIR/${res}.srs" "package/luci-app-homeproxy/root/etc/homeproxy/resources/${res}.srs"
    cp -f "$RULESET_STAGE_DIR/ruleset.ver" "package/luci-app-homeproxy/root/etc/homeproxy/resources/${res}.ver"
    echo "==> MetaCubeX ${res} ruleset staged into package/luci-app-homeproxy."
  else
    echo "WARN: Failed to download MetaCubeX ${res}.srs; keeping in-repo fallback ruleset." >&2
  fi
done
find package/luci-app-homeproxy package/sing-box -type f -exec touch {} +

# 同步 sing-box 核心到 SagerNet/sing-box 最新 1.15.x release（含自定义补丁预检，失败自动回退到仓库内置版本）
if [ -f package/sing-box/Makefile ]; then
  sb_current_ver="$(sed -n 's/^PKG_UPSTREAM_VERSION:=//p' package/sing-box/Makefile | head -n 1 | tr -d '\r')"
  sb_auth_header=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    sb_auth_header=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  sb_latest_tag="$(
    curl -fsSL --connect-timeout 10 -m 20 \
      -H "Accept: application/vnd.github+json" \
      "${sb_auth_header[@]}" \
      "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20" 2>/dev/null \
      | jq -r '[.[] | select((.draft | not) and (.tag_name | test("^v1\\.15\\.[0-9]+")))] | sort_by(.published_at) | last | .tag_name // empty' 2>/dev/null || true
  )"
  sb_latest_ver="${sb_latest_tag#v}"

  if [ -z "$sb_latest_ver" ]; then
    echo "WARN: Failed to query latest sing-box 1.15.x release; keeping Makefile version ${sb_current_ver:-unknown}." >&2
  elif [ "$sb_latest_ver" = "$sb_current_ver" ]; then
    echo "==> sing-box Makefile already up to date (${sb_current_ver})."
  else
    sb_tar_url="https://codeload.github.com/SagerNet/sing-box/tar.gz/v${sb_latest_ver}"
    sb_stage_dir="$(mktemp -d)"
    sb_tar="${sb_stage_dir}/sing-box-${sb_latest_ver}.tar.gz"
    sb_ok=1

    if ! retry curl -fsSL --connect-timeout 15 -m 120 -o "$sb_tar" "$sb_tar_url"; then
      echo "WARN: Failed to download sing-box v${sb_latest_ver}; keeping ${sb_current_ver}." >&2
      sb_ok=0
    elif [ ! -s "$sb_tar" ]; then
      echo "WARN: Downloaded sing-box v${sb_latest_ver} tarball is empty; keeping ${sb_current_ver}." >&2
      sb_ok=0
    elif ! tar -xzf "$sb_tar" -C "$sb_stage_dir"; then
      echo "WARN: Failed to extract sing-box v${sb_latest_ver}; keeping ${sb_current_ver}." >&2
      sb_ok=0
    else
      sb_src_dir="${sb_stage_dir}/sing-box-${sb_latest_ver}"
      if [ ! -d "$sb_src_dir" ]; then
        echo "WARN: Extracted sing-box v${sb_latest_ver} dir missing; keeping ${sb_current_ver}." >&2
        sb_ok=0
      else
        for sb_patch in package/sing-box/patches/*.patch; do
          [ -f "$sb_patch" ] || continue
          if ! patch -p1 --batch --forward -d "$sb_src_dir" < "$sb_patch" >/dev/null 2>&1; then
            echo "WARN: sing-box patch ${sb_patch} does not apply cleanly to v${sb_latest_ver}; keeping ${sb_current_ver}." >&2
            sb_ok=0
            break
          fi
        done
      fi
    fi

    if [ "$sb_ok" -eq 1 ]; then
      sb_hash="$(sha256sum "$sb_tar" | awk '{print $1}')"
      if [ -n "$sb_hash" ]; then
        sed -i "s|^PKG_UPSTREAM_VERSION:=.*|PKG_UPSTREAM_VERSION:=${sb_latest_ver}|" package/sing-box/Makefile
        sed -i "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" package/sing-box/Makefile
        sed -i "s|^PKG_HASH:=.*|PKG_HASH:=${sb_hash}|" package/sing-box/Makefile
        mkdir -p dl && cp -f "$sb_tar" "dl/sing-box-${sb_latest_ver}.tar.gz"
        echo "==> Updated sing-box Makefile: ${sb_current_ver:-unknown} -> ${sb_latest_ver} (sha256: ${sb_hash})"
      else
        echo "WARN: Failed to compute sha256 for sing-box v${sb_latest_ver}; keeping ${sb_current_ver}." >&2
      fi
    fi
    rm -rf "$sb_stage_dir"
  fi
fi

# 同步 Lucky 核心到官方发布源（release.66666.host）最新正式版或 beta 版，避免上游 luci-app-lucky/GitHub 滞后导致固件降级
if [ -f package/luci-app-lucky/lucky/Makefile ]; then
  lucky_entry="$(
    curl -fsSL --connect-timeout 10 -m 20 -H "Accept: application/json" https://release.66666.host/.lucky-browse.json 2>/dev/null \
      | jq -r '
          .[]
          | select(.is_dir == true)
          | .name as $dir
          | select($dir | test("^v[0-9]+\\.[0-9]+\\.[0-9]+([-._]?(alpha|beta|rc)[0-9._-]*)?$"; "i"))
          | ($dir | capture("^v(?<ver>[0-9]+\\.[0-9]+\\.[0-9]+)(?<pre>[-._]?(?:alpha|beta|rc)[0-9._-]*)?$"; "i")) as $m
          | "\($m.ver) \(if ($m.pre // "") == "" then 1 else 0 end) \($dir)"
        ' 2>/dev/null \
      | sort -k1,1V -k2,2n -k3,3V \
      | tail -n 1 || true
  )"
  if [ -n "$lucky_entry" ]; then
    read -r lucky_latest_ver _ lucky_release_dir <<< "$lucky_entry"
  else
    lucky_latest_ver="3.10.0"
    lucky_release_dir="v3.10.0beta"
  fi
  lucky_current_ver="$(sed -n 's/^PKG_VERSION:=//p' package/luci-app-lucky/lucky/Makefile | head -n 1)"
  lucky_current_url="$(sed -n 's/^PKG_SOURCE_URL:=//p' package/luci-app-lucky/lucky/Makefile | head -n 1)"
  lucky_target_url="https://release.66666.host/${lucky_release_dir}/\$(PKG_VERSION)_lucky"
  lucky_probe_url="https://release.66666.host/${lucky_release_dir}/${lucky_latest_ver}_lucky/lucky_${lucky_latest_ver}_Linux_arm64.tar.gz"

  if [ -n "$lucky_latest_ver" ] && [ "$(printf '%s\n%s\n' "${lucky_current_ver:-0}" "$lucky_latest_ver" | sort -V | tail -n 1)" = "$lucky_latest_ver" ] && { [ "$lucky_latest_ver" != "$lucky_current_ver" ] || [ "$lucky_current_url" != "$lucky_target_url" ]; }; then
    if curl -fsSI --connect-timeout 10 -m 20 "$lucky_probe_url" >/dev/null 2>&1; then
      sed -i "s|^PKG_VERSION:=.*|PKG_VERSION:=${lucky_latest_ver}|" package/luci-app-lucky/lucky/Makefile
      sed -i "s|^PKG_SOURCE_URL:=.*|PKG_SOURCE_URL:=${lucky_target_url}|" package/luci-app-lucky/lucky/Makefile
      sed -i "s|^PKG_HASH:=.*|PKG_HASH:=skip|" package/luci-app-lucky/lucky/Makefile
      echo "==> Updated lucky core Makefile: ${lucky_current_ver:-unknown} -> ${lucky_latest_ver} (dir: ${lucky_release_dir}, source: release.66666.host)"
    else
      echo "WARN: Lucky ${lucky_release_dir} tarball unreachable at ${lucky_probe_url}; keeping Makefile version ${lucky_current_ver:-unknown}." >&2
    fi
  else
    echo "==> Lucky core Makefile already up to date (${lucky_current_ver:-unknown})."
  fi
fi

# 同步 EasyTier 核心到 GitHub nightly release（https://github.com/EasyTier/EasyTier/releases/tag/nightly）
if [ -d package/luci-app-easytier ] && [ -f package/luci-app-easytier/easytier/Makefile ]; then
  et_asset_tag="$(
    curl -fsSL --connect-timeout 10 -m 20 "https://github.com/EasyTier/EasyTier/releases/download/nightly/SHA256SUMS" 2>/dev/null \
      | tr -d '\r' \
      | sed -n 's|.*easytier-linux-aarch64-\([^[:space:]]*\)\.zip$|\1|p' \
      | head -n 1 || true
  )"
  if [ -z "$et_asset_tag" ]; then
    et_asset_tag="$(
      curl -fsSL --connect-timeout 10 -m 20 -H "Accept: application/vnd.github+json" "https://api.github.com/repos/EasyTier/EasyTier/releases/tags/nightly" 2>/dev/null \
        | jq -r '.assets[].name' 2>/dev/null \
        | sed -n 's|^easytier-linux-aarch64-\(.*\)\.zip$|\1|p' \
        | head -n 1 || true
    )"
  fi
  et_asset_tag="${et_asset_tag:-v2.7.1}"
  et_pkg_ver="$(printf '%s\n' "$et_asset_tag" | sed 's/^v//; s/-/_/g')"
  et_probe_url="https://github.com/EasyTier/EasyTier/releases/download/nightly/easytier-linux-aarch64-${et_asset_tag}.zip"
  et_current_ver="$(sed -n 's/^EASYTIER_VERSION=//p' package/luci-app-easytier/version.mk 2>/dev/null | head -n 1)"

  if [ -n "$et_pkg_ver" ] && curl -fsSLI --connect-timeout 10 -m 20 "$et_probe_url" >/dev/null 2>&1; then
    if [ -f package/luci-app-easytier/version.mk ]; then
      sed -i "s|^EASYTIER_VERSION=.*|EASYTIER_VERSION=${et_pkg_ver}|" package/luci-app-easytier/version.mk
    fi
    for et_mk in package/luci-app-easytier/easytier/Makefile package/luci-app-easytier/easytier-noweb/Makefile; do
      [ -f "$et_mk" ] || continue
      sed -i "s|https://github.com/EasyTier/EasyTier/releases/download/v\$(PKG_VERSION)/[^[:space:]]*\.zip|https://github.com/EasyTier/EasyTier/releases/download/nightly/easytier-linux-\$(APP_ARCH)-${et_asset_tag}.zip|g" "$et_mk"
    done
    echo "==> Updated EasyTier Makefile to nightly (${et_current_ver:-unknown} -> ${et_pkg_ver}, asset: ${et_asset_tag})"
  else
    echo "WARN: EasyTier nightly asset unreachable at ${et_probe_url}; keeping version ${et_current_ver:-unknown}." >&2
  fi
fi

chmod +x package/luci-app-homeproxy/root/etc/init.d/homeproxy package/luci-app-homeproxy/root/etc/uci-defaults/* package/luci-app-homeproxy/root/etc/homeproxy/scripts/*.sh package/luci-app-homeproxy/root/etc/homeproxy/scripts/*.uc package/luci-app-homeproxy/root/usr/libexec/* package/sing-box/files/sing-box.init package/base-files/files/usr/libexec/dnsmasq-dhcp-guard package/base-files/files/etc/init.d/dnsmasq-dhcp-guard package/base-files/files/etc/uci-defaults/99-roc-dnsmasq-fix 2>/dev/null || true
chmod +x package/luci-app-athena-led/root/etc/init.d/athena_led package/luci-app-athena-led/root/usr/sbin/athena-led 2>/dev/null || true
chmod -R a+rX package/luci-app-homeproxy/root/etc/homeproxy/dashboard package/luci-app-homeproxy/root/etc/homeproxy/resources 2>/dev/null || true

