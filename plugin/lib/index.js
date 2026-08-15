// dsh-remote-plugin — dsh-remote 配套通知插件（host 平面）
// 监听 goal/changed：任务完成 / 阻塞时，把通知推送到已配置的通道
// （Bark / Server酱 / Telegram / 自定义 webhook，配置由 dsh-remote notify-config 管理，
//   文件位于 ${DSH_REMOTE_DIR:-/opt/dsh-remote}/notify.json）
import fs from 'node:fs';
import path from 'node:path';

export const name = 'dsh-remote-plugin';
export const inject = [];

function readConfig() {
  const dir = process.env.DSH_REMOTE_DIR || '/opt/dsh-remote';
  try {
    return JSON.parse(fs.readFileSync(path.join(dir, 'notify.json'), 'utf8'));
  } catch {
    return {};
  }
}

async function send(cfg, title, body) {
  const jobs = [];
  if (cfg.bark) {
    const base = cfg.bark.startsWith('http')
      ? cfg.bark.replace(/\/+$/, '')
      : `https://api.day.app/${cfg.bark}`;
    jobs.push(fetch(`${base}/${encodeURIComponent(title)}/${encodeURIComponent(body)}`, { method: 'POST' }).catch(() => {}));
  }
  if (cfg.serverchan) {
    jobs.push(fetch(`https://sctapi.ftqq.com/${cfg.serverchan}.send`, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ title, desp: body }),
    }).catch(() => {}));
  }
  if (cfg.telegram?.botToken && cfg.telegram?.chatId) {
    jobs.push(fetch(`https://api.telegram.org/bot${cfg.telegram.botToken}/sendMessage`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ chat_id: cfg.telegram.chatId, text: `${title}\n${body}` }),
    }).catch(() => {}));
  }
  if (cfg.webhook) {
    jobs.push(fetch(cfg.webhook, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ title, body, ts: Date.now() }),
    }).catch(() => {}));
  }
  await Promise.allSettled(jobs);
}

export function apply(ctx) {
  let lastPhase = new Map(); // goal id -> phase，避免重复推送

  const off = ctx.on('goal/changed', (ev) => {
    try {
      const id = ev?.goal?.id ?? ev?.id ?? ev?.snapshot?.id;
      const phase = ev?.snapshot?.phase ?? ev?.goal?.phase ?? ev?.phase;
      const reason = ev?.snapshot?.blockedReason ?? ev?.blockedReason ?? '';
      if (!id || !phase || lastPhase.get(id) === phase) return;
      lastPhase.set(id, phase);
      if (lastPhase.size > 64) { // 简单防泄漏
        const first = lastPhase.keys().next().value;
        lastPhase.delete(first);
      }

      const cfg = readConfig();
      const hasChannel = cfg.bark || cfg.serverchan || cfg.webhook
        || (cfg.telegram?.botToken && cfg.telegram?.chatId);
      if (!hasChannel) return;

      if (phase === 'complete') {
        send(cfg, '✅ DSH 任务完成', `目标已完成：${String(id)}\n（配置通知：sudo dsh-remote notify-config set --help 查看用法）`);
      } else if (phase === 'blocked') {
        send(cfg, '⚠️ DSH 任务阻塞', `目标被阻塞：${String(id)}${reason ? `\n原因：${reason}` : ''}`);
      }
    } catch (e) {
      console.error('[dsh-remote-plugin] notification error:', e);
    }
  });

  return () => off();
}
