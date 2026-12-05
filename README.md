# upgrade_ubuntu_to_lastest_lts

把 Ubuntu 一键升级到最新 LTS。支持监督模式与无人值守多跳升级：自动重启、开机续跑、失败即停，全程有状态、有日志、可审计。

> 版本 2.1 · 仅支持 Ubuntu amd64（14.04 – 26.04）

## 为什么还需要它，而不是让 AI Agent 直接升级

AI Agent 擅长临场诊断，但系统大版本升级是一次跨越多次重启、耗时几十分钟到数小时的**不可逆**操作。这类任务需要的不是“聪明”，而是**确定性和连续性**：

| 维度 | 本脚本 | 在线 AI 会话 |
| --- | --- | --- |
| 跨重启续跑 | 状态写入磁盘，systemd 开机自动继续下一跳 | 会话随重启 / 断网丢失，需要人为重新接续 |
| 行为确定性 | 同一输入得到同一流程，失败点可复现 | 受模型、上下文、网络影响，结果不完全可复现 |
| 可审计 | 约 750 行 bash，可逐行审查 | 推理过程与下一步动作难以完整预审 |
| 运行依赖 | 全新 VPS 自带 bash + coreutils 即可 | 需要先安装 Agent、配置凭据和网络 |
| 成本 | 免费、离线可读 | 按 token 计费，长任务成本更高 |
| 不可逆操作护栏 | 预演、探测重试、跳数上限、失败不自动重启 | 依赖 Agent 自行遵守，缺少底层强制 |

结论：**把确定性留给脚本，把判断力留给 Agent**。Agent 负责读日志、诊断卡点和给出修复建议；真正执行升级、重启、卸载时调用本脚本，而不是绕过它手敲命令。

## 快速开始

```bash
# 1. 首次务必预演：走完全部检查，但不升级、不重启、不装单元
sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto --dry-run

# 2. 确认无误后正式执行（无人值守多跳升级）
sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto

# 3. 只升到指定 LTS（示例：22.04）
sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto --target=22.04
```

偏好盯着看日志、不自动重启时，用默认的监督模式：

```bash
sudo ./upgrade_ubuntu_to_lastest_lts.sh
```

脚本会在后台执行升级，前台实时输出日志；按 `Ctrl+C` 只退出日志查看，不影响后台升级。

## 参数

```text
--auto              无人值守：多跳升级 + 自动重启 + systemd 开机续跑
--dry-run           预演：执行全部判断与日志，不真正升级/重启/装单元
--target=XX.YY      升级到指定 LTS 为止（默认升到最新可用 LTS）
--no-reboot         配合 --auto：每跳完成后不自动重启
--reboot-delay=N    自动重启倒计时秒数（默认 60）
--uninstall         移除续跑单元与状态，停止自动续跑
--from-boot         内部使用：由 systemd 开机时调用，不建议手动使用
```

`--target`、`--no-reboot`、`--reboot-delay` 会写入状态文件，**重启续跑时继续生效**，不会在第二跳恢复默认值。

## 工作流程

1. **预检**：检查命令、发行版/架构、LTS 版本、`Prompt` 配置、第三方源、磁盘空间、软件源可达性。
2. **暂停自动更新**：升级期间停止 `apt-daily*` 与 `unattended-upgrades`，避免开机时 dpkg 锁冲突；结束后恢复。
3. **探测升级**：最多重试 3 次、每次间隔 20 秒。只有明确得到 `No new release found` 才判定“已是最新”；网络失败会停止而不是误报完成。
4. **逐跳升级**：`apt update` → `apt upgrade`（保留原配置）→ `do-release-upgrade` 非交互模式 → 清理。
5. **重启续跑**：安装 `ubuntu-auto-lts-upgrade.service`，重启后自动继续下一跳；跳数、起始版本、目标版本都从状态文件恢复。
6. **完成清理**：到达目标或没有更多 LTS 后移除单元，保留状态与日志。

## 取消与卸载

```bash
# 自动重启倒计时内取消本次重启（需 root）
sudo touch /run/cancel-auto-reboot

# 停止自动续跑并清理单元/状态
sudo ./upgrade_ubuntu_to_lastest_lts.sh --uninstall
```

## 日志与状态

- 运行日志：`/var/log/ubuntu_ultimate_upgrade_*.log`（默认保留最近 10 份）
- 升级器日志：`/var/log/dist-upgrade/main.log`
- 状态文件：`/var/lib/ubuntu_ultimate_upgrade.state`
- systemd 单元：`/etc/systemd/system/ubuntu-auto-lts-upgrade.service`
- 安装副本：`/usr/local/sbin/ubuntu-auto-lts-upgrade.sh`

## 安全须知

- **先做快照/备份再升级**。大版本升级不可逆，失败时最可靠的恢复方式是回滚快照。
- 升级失败时脚本不会自动重启；请先在当前系统里排查，不要急于重启。
- 故障修复常用命令：`sudo dpkg --configure -a`、`sudo apt-get -f install`。
- 升级过程中 `do-release-upgrade` 通常会禁用第三方源（PPA、Docker 等）；升级完成后需按需重新启用。
- 若 `Prompt=never` 导致无法探测升级，脚本会先备份 `/etc/update-manager/release-upgrades`，再改为 `Prompt=lts`。
- 脚本不会上传任何数据，也不依赖任何在线服务。

## 兼容性与限制

- 仅支持 Ubuntu 官方发行版、amd64 架构；Linux Mint 等衍生版会直接拒绝。
- 需要 systemd（多跳续跑依赖 systemd；无 systemd 时只能监督模式手动重启接续）。
- 根分区至少约 5GB（检测到 `ubuntu-desktop` 时按 10GB 要求）；`/boot`、`/var` 为独立分区时也会检查。
- 已 EOL 的系统如果软件源 404，需要先把源切换到 `old-releases.ubuntu.com`。
- 容器 / OpenVZ 等不支持重启或 systemd 的环境无法使用无人值守模式。
- 没有任何脚本能替代快照回滚；请把“可恢复”当作升级方案的一部分。

## 给 AI Agent 的使用约定

建议 Agent 遵守以下边界：

- **可以做**：读取日志与状态文件、执行 `--dry-run`、运行只读诊断命令、给出参数建议。
- **必须先获得人工确认**：真正执行升级、重启、取消重启、`--uninstall`。
- **不要做**：直接修改状态文件或 systemd 单元来“跳过”检查；绕过 `--dry-run` 直接升级。
- 推荐流程：Agent 先跑 `--dry-run` 并解释结果 → 人工确认快照已就绪 → 执行 `--auto` → Agent 在每跳重启后读取日志并汇报下一步。
