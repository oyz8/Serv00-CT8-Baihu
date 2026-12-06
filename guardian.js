// baihu-guardian v1
// 白虎面板守护进程：跑在 serv00/ct8 的 Node.js 站点（Passenger）里，不用主机 crontab。
// 每隔几秒检查一次 baihu 进程在不在，不在就拉起 start.sh。
// 只提供只读状态页，没有任何控制动作，所以不需要登录。
// 配置在同目录 guardian.json（install.sh 写入）：{ baihuDir, checkIntervalSec, port }
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');
const { execFile, spawn } = require('child_process');

const CFG_FILE = path.join(__dirname, 'guardian.json');
let cfg = { baihuDir: path.join(process.env.HOME || '', 'baihu'), checkIntervalSec: 10, port: 3000 };
try {
  const saved = JSON.parse(fs.readFileSync(CFG_FILE, 'utf8'));
  cfg = Object.assign(cfg, saved);
} catch (e) { /* 没配置文件就用默认 */ }

const startScript = path.join(cfg.baihuDir, 'start.sh');
const logFile = path.join(cfg.baihuDir, 'logs', 'baihu.log');
const startedAt = Date.now();
let lastCheck = null;
let lastSpawn = 0;
let baihuUp = null;
let spawning = false;

function ts() { return new Date().toISOString(); }
function log(msg) { console.log(`[guardian ${ts()}] ${msg}`); }

function spawnBaihu() {
  const now = Date.now();
  if (spawning || now - lastSpawn < 30000) return;
  spawning = true;
  lastSpawn = now;
  try { fs.mkdirSync(path.dirname(logFile), { recursive: true }); } catch (e) {}
  let fd;
  try { fd = fs.openSync(logFile, 'a'); } catch (e) { fd = 'ignore'; }
  const child = spawn('bash', [startScript], {
    cwd: cfg.baihuDir,
    detached: true,
    stdio: ['ignore', fd, fd],
  });
  child.on('error', (err) => log(`拉起失败: ${err.message}`));
  child.unref();
  spawning = false;
  log(`baihu 不在，已拉起 start.sh (pid ${child.pid})`);
}

function check() {
  execFile('pgrep', ['-x', 'baihu'], (err) => {
    lastCheck = ts();
    baihuUp = !err;
    if (err) spawnBaihu();
  });
}

const server = http.createServer((req, res) => {
  const body = JSON.stringify({
    guardian: 'baihu-guardian',
    baihu: baihuUp === null ? 'unknown' : (baihuUp ? 'running' : 'down'),
    lastCheck,
    lastSpawn: lastSpawn ? new Date(lastSpawn).toISOString() : null,
    guardianUptimeSec: Math.floor((Date.now() - startedAt) / 1000),
  }, null, 2);
  res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(body + '\n');
});

server.listen(cfg.port, () => {
  log(`守护进程已启动，端口 ${cfg.port}，每 ${cfg.checkIntervalSec} 秒检查 baihu`);
  check();
  setInterval(check, Math.max(5, cfg.checkIntervalSec) * 1000);
});
