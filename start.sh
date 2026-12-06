#!/usr/bin/env bash
# 白虎面板 serv00/ct8 启动包装
# 端口由 install.sh 分配并预留（devil port），写在 ~/.baihu.port；
# 每次启动前把端口同步进 configs/config.ini，这样从别的机器还原的
# 备份（config.ini 里是旧端口）也能直接用。
set -eu
cd "$(dirname "$0")"
mkdir -p logs
if [ -f "$HOME/.baihu.port" ] && [ -f configs/config.ini ]; then
    P=$(tr -d '[:space:]' < "$HOME/.baihu.port")
    case "$P" in
        ''|*[!0-9]*) ;;
        # FreeBSD sed -i 要带参数，用临时文件重写以兼容 BSD/GNU
        *) sed "s/^port = .*/port = $P/" configs/config.ini > configs/config.ini.tmp \
               && mv configs/config.ini.tmp configs/config.ini ;;
    esac
fi
# 面板「语言依赖」要用 mise（装在 ~/.local/bin），任务里用 mise 装的语言走 shims 目录
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"
exec ./baihu server
