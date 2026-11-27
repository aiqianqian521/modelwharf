'use strict';
/**
 * 解锁被永久锁定的管理后台登录来源 IP。
 *
 *   node scripts/unlock-admin.js              # 清空全部锁定（返回所有被解锁的 IP）
 *   node scripts/unlock-admin.js 1.2.3.4      # 只解锁指定 IP
 *   node scripts/unlock-admin.js --list       # 只查看当前锁定记录，不解锁
 *
 * 必须在网关所在机器、项目目录下执行（与网关共用同一个 data/wharf.db）。
 * 网关运行中执行也安全：记录写库，网关每次登录都会重新查库。
 */
const path = require('path');
const ROOT = path.join(__dirname, '..');
const { db } = require(path.join(ROOT, 'src', 'store'));

const arg = process.argv[2];

function listLocked() {
  const rows = db.prepare('SELECT ip, fails, first_at, last_at, locked_at FROM admin_login_fail ORDER BY last_at DESC').all();
  if (!rows.length) { console.log('当前无任何失败/锁定记录。'); return; }
  console.log('ip | fails | 首次失败 | 最后失败 | 锁定时间');
  for (const r of rows) {
    const fmt = (t) => (t ? new Date(t * 1000).toLocaleString('zh-CN') : '-');
    console.log(`${r.ip} | ${r.fails} | ${fmt(r.first_at)} | ${fmt(r.last_at)} | ${r.locked_at ? fmt(r.locked_at) : '未锁定'}`);
  }
}

if (arg === '--list') {
  listLocked();
} else if (arg) {
  const ip = String(arg).replace(/^::ffff:/, '');
  const r = db.prepare('DELETE FROM admin_login_fail WHERE ip=?').run(ip);
  console.log(`已解锁 ${ip}（影响 ${r.changes} 行）`);
} else {
  const before = db.prepare('SELECT COUNT(*) c FROM admin_login_fail').get().c;
  db.prepare('DELETE FROM admin_login_fail').run();
  console.log(`已清空全部登录失败记录，共 ${before} 条。`);
}
