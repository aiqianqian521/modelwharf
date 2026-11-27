#!/bin/bash
# modelwharf 云服务器部署脚本（在目标服务器上以 root 执行）
#
# 用法：
#   scp -r <本地项目目录>/* root@<SERVER_IP>:/opt/modelwharf/    # 先传文件
#   ssh root@<SERVER_IP>
#   WH_ADMIN_PASSWORD='<强密码>' bash /opt/modelwharf/deploy-cloud.sh <SERVER_IP>
#
# 也可分步：
#   SERVER_IP=203.0.113.10 WH_ADMIN_PASSWORD='xxx' ./deploy-cloud.sh
#
# 说明：SERVER_IP 只用于最后打印访问地址，脚本本身不发起任何网络连接。

set -euo pipefail

SERVER_IP="${1:-${SERVER_IP:-}}"
APP_DIR="${APP_DIR:-/opt/modelwharf}"
PORT="${WH_PORT:-8317}"

if [ -z "$SERVER_IP" ]; then
  echo "用法：WH_ADMIN_PASSWORD='<强密码>' $0 <SERVER_IP>" >&2
  echo "      SERVER_IP 只用于打印访问地址，例如 203.0.113.10" >&2
  exit 1
fi

echo "=== modelwharf 云服务器部署 ==="
echo "时间：$(date)"
echo "目标目录：$APP_DIR   端口：$PORT"
echo ""

# 0. 项目文件就位检查（避免装完依赖才发现目录是空的）
echo "[1/7] 检查项目文件..."
if [ ! -f "$APP_DIR/package.json" ]; then
  echo "错误：$APP_DIR/package.json 不存在。" >&2
  echo "请先上传项目文件：scp -r <本地项目目录>/* root@$SERVER_IP:$APP_DIR/" >&2
  exit 1
fi
if [ ! -f "$APP_DIR/src/server.js" ]; then
  echo "错误：$APP_DIR/src/server.js 不存在，项目文件不完整。" >&2
  exit 1
fi
mkdir -p "$APP_DIR/data" "$APP_DIR/logs"
chmod 700 "$APP_DIR/data" "$APP_DIR/logs"
cd "$APP_DIR"

# 1. Node.js
echo "[2/7] 检查 Node.js..."
if ! command -v node >/dev/null 2>&1; then
  echo "未检测到 Node.js，尝试通过 nodesource 安装 22.x ..."
  if command -v dnf >/dev/null 2>&1; then
    curl -fsSL https://rpm.nodesource.com/setup_22.x | bash -
    dnf install -y nodejs
  elif command -v yum >/dev/null 2>&1; then
    curl -fsSL https://rpm.nodesource.com/setup_22.x | bash -
    yum install -y nodejs
  else
    echo "错误：未找到 dnf/yum，请手动安装 Node.js 22 后重跑。" >&2
    exit 1
  fi
fi
echo "Node.js 版本：$(node -v)"
# package.json engines 要求 >=22.19.0；旧版会因 API 差异在运行时才炸，提前拦下
NODE_MAJOR=$(node -p "process.versions.node.split('.')[0]" 2>/dev/null || echo 0)
if [ "${NODE_MAJOR:-0}" -lt 22 ]; then
  echo "错误：当前 Node 主版本为 ${NODE_MAJOR}，modelwharf 要求 >= 22.19.0。" >&2
  echo "请升级：curl -fsSL https://rpm.nodesource.com/setup_22.x | bash - && yum install -y nodejs" >&2
  exit 1
fi

# 2. 依赖安装（node_modules 不入库，必须本地装）
#    better-sqlite3 是原生模块；glibc 较老的系统（如 glibc < 2.34）没有预编译包，
#    必须本地编译，所以先确保有 gcc/make/python3，否则 npm install 会失败。
echo "[3/7] 安装依赖（npm ci 优先，失败回退 npm install）..."
if ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
  echo "缺少编译工具链，尝试安装 gcc / make / python3 ..."
  if command -v dnf >/dev/null 2>&1; then
    dnf install -y gcc gcc-c++ make python3 || echo "警告：工具链安装失败，原生模块可能编译不过" >&2
  elif command -v yum >/dev/null 2>&1; then
    yum install -y gcc gcc-c++ make python3 || echo "警告：工具链安装失败，原生模块可能编译不过" >&2
  fi
fi
if [ -f package-lock.json ]; then
  npm ci --omit=dev || npm install --omit=dev
else
  npm install --omit=dev
fi

# 原生模块自检：装完不代表能加载（ABI / glibc 不匹配会在这里暴露，而不是等上线后）
echo "检查原生模块可加载性..."
if ! node -e "require('better-sqlite3-multiple-ciphers'); require('better-sqlite3'); require('express'); console.log('依赖 OK')"; then
  echo "错误：依赖无法加载（多见于原生模块编译失败或 Node 版本不匹配）。" >&2
  echo "排查：npm rebuild better-sqlite3 better-sqlite3-multiple-ciphers  或  node -v 确认 >= 22.19" >&2
  exit 1
fi

# 3. 生成 .env（用 printf 逐行写，避免 heredoc 变量不展开的坑）
echo "[4/7] 生成 .env..."
ADMIN_PWD="${WH_ADMIN_PASSWORD:-}"
if [ -z "$ADMIN_PWD" ]; then
  ADMIN_PWD="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  echo "未提供 WH_ADMIN_PASSWORD，已随机生成后台密码：$ADMIN_PWD"
  echo ">>> 请立刻记录，脚本结束后只能从 .env 查看 <<<"
fi
umask 077
{
  printf 'WH_HOST=0.0.0.0\n'
  printf 'WH_PORT=%s\n' "$PORT"
  printf 'WH_ADMIN_PASSWORD=%s\n' "$ADMIN_PWD"
  printf 'WH_DATA_DIR=%s/data\n' "$APP_DIR"
  printf 'WH_LOG_DIR=%s/logs\n' "$APP_DIR"
} > "$APP_DIR/.env"
chmod 600 "$APP_DIR/.env"
unset ADMIN_PWD
echo ".env 已写入，权限 600。"

# 4. 防火墙
echo "[5/7] 配置防火墙..."
if command -v firewall-cmd >/dev/null 2>&1; then
  if firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$PORT/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
    echo "firewalld 已放行 $PORT/tcp"
  else
    echo "firewalld 未运行，跳过（请确认云平台安全组已放行 $PORT）"
  fi
else
  echo "firewalld 未安装，跳过（请确认云平台安全组已放行 $PORT）"
fi

# 5. systemd 服务
echo "[6/7] 创建 systemd 服务..."
cat > /etc/systemd/system/modelwharf.service << EOF
[Unit]
Description=modelwharf AI Gateway
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=$APP_DIR
EnvironmentFile=$APP_DIR/.env
ExecStart=$(command -v node) src/server.js
Restart=always
RestartSec=10
# 安全加固建议：改用专用非 root 用户运行（见 README「云端部署」章节）
# User=modelwharf

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable modelwharf >/dev/null 2>&1 || true
systemctl restart modelwharf

# 6. 健康检查
echo "[7/7] 健康检查..."
ok=0
for i in $(seq 1 15); do
  if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then ok=1; break; fi
  sleep 1
done
if [ "$ok" -eq 1 ]; then
  echo "健康检查通过：http://127.0.0.1:$PORT/health"
else
  echo "警告：15 秒内 /health 未就绪，请查看日志：journalctl -u modelwharf -n 50" >&2
fi

echo ""
echo "=== 部署完成 ==="
echo "网关地址：http://$SERVER_IP:$PORT"
echo "管理后台：http://$SERVER_IP:$PORT/admin"
echo "后台密码：见 $APP_DIR/.env 的 WH_ADMIN_PASSWORD（权限 600）"
echo ""
echo "下一步必做："
echo "1) 打开 $APP_DIR/data/wharf.db 权限确认 600：chmod 600 $APP_DIR/data/wharf.db"
echo "2) 登录后台立即创建至少一个 API Key（未创建任何 Key 时网关为开放模式）"
echo "3) 收紧 /admin 暴露面：安全组只放行运维 IP，或前置 Nginx + allow/deny"
echo "4) 跨不可信网络请加 HTTPS 反向代理，否则 Bearer token 明文过网"
echo ""
echo "日志：journalctl -u modelwharf -f"