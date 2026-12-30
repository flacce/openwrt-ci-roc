# OpenWrt CI Roc

基于 GitHub Actions 的高通 IPQ60XX（`qualcommax/ipq60xx`）OpenWrt / ImmortalWrt 自动化云编译仓库，集成三层构建缓存与定制代理/网络组件，每日自动构建并发布至 [Releases](https://github.com/flacce/openwrt-ci-roc/releases)。

> [!IMPORTANT]
> - **免责声明**：本人不对任何人因使用本固件所遭受的任何理论或实际损失承担责任。
> - **合规提示**：本固件禁止用于任何商业用途，请务必严格遵守相关法律法规。

---

## 默认固件信息

- **管理地址**：`10.0.0.1`
- **主机名**：`Roc`
- **默认账户**：`root`（默认无密码）
- **默认主题**：`luci-theme-aurora`

---

## 构建目标与工作流

| 工作流 | 源码仓库与分支 | 配置文件 | 定时构建（北京时间） | 发布 Tag |
| :--- | :--- | :--- | :---: | :--- |
| [IPQ60XX-LibWrt](.github/workflows/IPQ60XX-LibWrt.yml) | [laipeng668/openwrt-6.x](https://github.com/laipeng668/openwrt-6.x) (`25.12-nss`) | `General.config` + `qualcommax-base.config` + `IPQ60XX.config` | 每日 04:15 | `IPQ60XX` |
| [JDCloud-ImmortalWrt](.github/workflows/JDCloud-ImmortalWrt.yml) | [laipeng668/immortalwrt](https://github.com/laipeng668/immortalwrt) (`openwrt-25.12`) | `General.config` + `qualcommax-base.config` + `JDCloud.config` | 每日 03:35 | `JDCloud` |

- **[reusable-openwrt-build.yml](.github/workflows/reusable-openwrt-build.yml)**：核心可复用编译工作流，支持 `dl` 下载缓存、`ccache` 编译缓存与 `staging` 工具链缓存（支持跨内核小版本前缀降级命中及旧缓存自动清理），构建完成后自动打包 APK 归档并生成 `.sha256sums` 校验文件上传至 Release。
- **[keepalive.yml](.github/workflows/keepalive.yml)**：定期保活工作流，避免 GitHub Actions 定时任务因长期无提交而被自动暂停。

---

## 核心定制特性

由 [scripts/Roc-script.sh](scripts/Roc-script.sh) 与 [packages/](packages) 在构建阶段自动完成：

- **内置同源 HomeProxy 与 Sing-Box**：内置定制版 `luci-app-homeproxy` 与同源 `sing-box` 源码包，构建时自动拉取 MetaCubeX 最新 `geoip_cn.srs` / `geosite_cn.srs` 规则集并预置。
- **第三方组件自动同步**：并行拉取 `luci-app-easytier`、`luci-app-lucky`、`luci-theme-aurora`、`luci-app-aurora-config`、`luci-app-athena-led`，并自动同步 Lucky 最新正式版/Beta 版与 EasyTier Nightly 核心版本。
- **平台兼容与稳定性增强**：
  - 将 IPQ6018 1.5GHz OPP 电压调整为 `0.95V`（兼容 6.12 补丁与 6.18+ 主线 DTS）。
  - 移除 `dnsmasq` 日志屏蔽限制，新增 `dnsmasq-dhcp-guard` 服务与 `ifup` 热插拔兜底脚本，防止开机或接口重连时遗漏 `dhcp-range`。

---

## 目录结构

```text
.
├── .github/workflows/   # GitHub Actions 构建与保活工作流
├── configs/             # 通用配置 (General)、平台基础配置 (qualcommax-base) 与机型配置
├── packages/            # 仓库内置定制软件包 (luci-app-homeproxy, sing-box)
├── scripts/             # 构建期自定义脚本 (Roc-script.sh)
├── LICENSE
└── README.md
```

---

## 自定义构建

1. **Fork 本仓库** 到个人 GitHub 账号。
2. **调整配置**：按需修改 `configs/` 下对应的 `.config` 文件（关闭默认启用的软件包需将 `=y` 改为 `=n` 或 `# CONFIG_... is not set`，仅加 `#` 注释无效）。
3. **定制脚本**：如需修改默认 IP、主机名、默认主题或增减第三方插件源，可直接编辑 [scripts/Roc-script.sh](scripts/Roc-script.sh)。
4. **触发编译**：在仓库 **Actions** 页面选择对应工作流点击 **Run workflow**，构建完成后前往 **Releases** 下载固件及 `.sha256sums` 校验文件。
