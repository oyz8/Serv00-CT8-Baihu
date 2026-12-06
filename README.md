# 白虎面板 serv00/ct8 一键安装脚本

> ⭐ **如果对你有帮助，欢迎点个 Star 支持一下！**
> 👉 注册地址：[serv00.com](https://www.serv00.com/) / [ct8.pl](https://www.ct8.pl/)

SSH 一条命令在 **serv00 / ct8 免费主机** 装好白虎面板：下载 FreeBSD 版、预留端口、建反向代理站点、保活、GitHub 备份全自动，不用进后台逐项设置。

FreeBSD 版程序由本仓库的 GitHub Actions 每天自动检查上游 [engigu/baihu-panel](https://github.com/engigu/baihu-panel) 的新版本并编译发行（tag 与上游版本号一致），安装脚本直接下载本仓库 Release。

---

## 📦 安装

SSH 登录后执行：

```bash
bash <(curl -sL https://raw.githubusercontent.com/oyz8/Serv00-CT8-Baihu/main/install.sh)
```

交互终端会先出菜单：

```
1) 全新安装（可选版本，旧数据备份到 baihu_backup_*）
2) 备份还原安装（可选版本，全新装 + 拉最新备份还原）
3) 从备份还原（不重装，只覆盖数据）
4) 升级（保留 data/configs，只换主程序）
5) 卸载
```

免交互用环境变量选模式：`INSTALL_MODE=fresh|restore|restore_only|upgrade|uninstall`，版本用 `BAIHU_VERSION=vX.Y.Z`。

脚本自动做完：下载白虎 FreeBSD 版到 `~/baihu` → 装 mise → 抓默认管理员密码 → 生成备份 Deploy Key → `devil binexec on` + 预留端口 + 建 proxy 站点（域名默认 `<用户名>.ct8.pl` / `<用户名>.serv00.net`，可用 `DOMAIN=` 改）→ 启动面板 + 装保活守护（`auto-keep.<用户名>` Node 站点，每 10 秒检查，进程不在自动拉起，不用 crontab）→ 健康检查 → 建「本机备份」任务（每天 04:00）。全新安装还会按免费版规格调好面板系统设置并生成通知 Token。

## 🔑 备份

备份走 GitHub Deploy Key（不用 `GH_TOKEN`、不用面板密码）：本机打包数据库+脚本+配置，git 推到你自己的备份仓库，保留最近 5 份（`KEEP_BACKUPS` 可改）。安装时先问要不要开备份，开的话再问仓库（`owner/repo`，输 `s` 取消）和分支（回车=`main`，新名字自动新建；多台机共用一个仓库时每台用不同分支）。配置在 `~/.config/baihu-backup.env`（600）。

安装结束会打印公钥，加到备份仓库：

```
备份仓库 → Settings → Deploy keys → Add deploy key
Title: baihu-backup
Key:   （粘贴脚本打印的公钥）
☑ Allow write access
```

没自动建成的「本机备份」任务自己建一个：命令 `bash backup.sh`，规则 `0 0 4 * * *`。

**失败通知**：备份成功不通知、失败才通知，走面板「消息推送」（PushPlus、Telegram 等面板支持的渠道，配好并启用即可，通知 Token 全新装时已自动生成；老安装没生成的，备份日志里会提示去生成）。`NOTIFY_MODE=off` 可关。

## ♻️ 还原

菜单选 2（或 `INSTALL_MODE=restore`）：先预检仓库可达且真有备份，再拉最新 `backup_*.zip` 还原（任务、脚本、设置全回来），还原后用原面板密码登录（忘了可在 `~/baihu` 目录跑 `./baihu resetpwd admin` 重置）。菜单 3 是不重装只还原数据。全新安装不还原旧备份。

Deploy Key 每台机一把；想共用就把旧机的 `~/.ssh/baihu_backup_ed25519` 拷到新机同路径，脚本会复用。

## 🔑 默认登录

用户名 `admin`，密码安装结束时打印（没抓到看 `tail ~/baihu/logs/baihu-init.log`）。

## ⚙️ 手动建站点（兜底）

```bash
devil binexec on
devil port add tcp <端口>
devil www add <你的域名> proxy localhost <端口>
bash ~/baihu/start.sh
```

保活由守护进程负责（自动装在 `auto-keep.<用户名>.ct8.pl` 这个 Node 站点里，serv00 是 `.serv00.net`，每 10 秒检查一次，不用 crontab）。守护站点没建成功时重跑安装命令选「升级」即可补装。

**外部保活要访问的地址就是守护地址** `http://auto-keep.<用户名>.ct8.pl`（serv00 是 `.serv00.net`；注意是 http 不是 https）。在 [cron-job.org](https://cron-job.org) 等外部监控里加一条每分钟访问它的监控即可，防止守护进程被主机休眠回收；浏览器打开根路径是主机默认页，想看面板状态访问 `http://auto-keep.<用户名>.ct8.pl/ping`。

## 📁 目录

```
~/baihu/                    # 主程序、start.sh、backup.sh、configs/、data/、logs/
~/domains/auto-keep.<用户名>.<后缀>/public_nodejs/  # 守护进程 app.js（保活用）
~/.baihu.port               # 预留的面板端口
~/.config/baihu-backup.env  # 备份配置（600，勿提交）
~/.ssh/baihu_backup_ed25519 # 备份私钥（勿外传）
```

## ❗ 常见问题

* **面板打不开**：看 `tail ~/baihu/logs/baihu.log`；进程不在守护进程 10 秒内会自动拉起，也可以手动跑 `bash ~/baihu/start.sh`。守护状态看 `http://auto-keep.<用户名>.ct8.pl/ping`（serv00 是 `.serv00.net`）。
* **日志提示没权限运行二进制**：`devil binexec on` 后退出 SSH 重新登录，再跑一次安装命令。
* **备份推送失败**：多半公钥没加或没勾 Allow write access；手动跑 `bash ~/baihu/backup.sh` 看报错。改面板密码不影响备份。
* **备份成功没收到通知**：正常，成功不通知。失败也没收到时看任务日志里的提示（没生成 Token / 没启用渠道）。
* **守护进程被主机休眠了**：外部保活访问的就是守护地址 `http://auto-keep.<用户名>.ct8.pl`（http 不是 https），在 [cron-job.org](https://cron-job.org) 等外部监控里加一条每分钟访问它的监控，保持它醒着。
* **升级**：重跑安装命令选「升级」，只换主程序，备份配置不动。
* **卸载**：重跑选「卸载」，删程序、数据、站点、端口和保活，备份仓库里的备份不受影响。

## ⚖️ 免责声明

本项目仅供学习与研究使用。使用本脚本产生的任何后果由使用者自行承担，请遵守 serv00 / ct8 的相关服务条款。
