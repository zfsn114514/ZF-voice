// LiveKit 本机节点信令连通诊断（Node 脚本，不依赖 Flutter / WebRTC 运行时）。
//
// 用途：在没有桌面客户端图形环境的情况下，程序化验证本机 LiveKit 节点可达、
// 本地签发的令牌能通过信令鉴权并加入房间；主播/观众两类令牌分别验证。
//
// 注意：本脚本只验证信令平面（WS 加入 / 鉴权），不建立 WebRTC 媒体连接，
// 因此轨道发布 / 远端订阅画面不在本脚本覆盖范围；媒体平面需由桌面客户端实跑确认。
//
// 运行（在 client/ 目录）：
//   $env:LIVEKIT_URL='ws://127.0.0.1:7880'
//   $env:LIVEKIT_KEY='<API Key>'
//   $env:LIVEKIT_SECRET='<API Secret>'
//   node tool/livekit_signaling_check.mjs
//
// 退出码：0 = 信令验证全部符合预期；1 = 有步骤失败。

import crypto from 'node:crypto';

const baseUrl = (process.env.LIVEKIT_URL || 'ws://127.0.0.1:7880').replace(/\/+$/, '');
const apiKey = (process.env.LIVEKIT_KEY || '').trim();
const apiSecret = (process.env.LIVEKIT_SECRET || '').trim();

const results = [];

function b64Url(buf) {
  return buf.toString('base64').replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
}

function mintToken({ identity, room, canPublish, canSubscribe, secret = apiSecret }) {
  const now = Math.floor(Date.now() / 1000);
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = Buffer.from(JSON.stringify({
    iss: apiKey,
    sub: identity,
    nbf: now,
    exp: now + 600,
    video: {
      roomJoin: true,
      room,
      canPublish: Boolean(canPublish),
      canSubscribe: Boolean(canSubscribe),
      canPublishData: false,
    },
  }));
  const input = `${b64Url(header)}.${b64Url(payload)}`;
  const sig = crypto.createHmac('sha256', secret).update(input).digest();
  return `${input}.${b64Url(sig)}`;
}

function probe({ label, token, expectReject = false, timeoutMs = 5000 }) {
  return new Promise((resolve) => {
    const url = `${baseUrl}/rtc?access_token=${encodeURIComponent(token)}&protocol=12&sdk=flutter&version=2.3.3&auto_subscribe=1`;
    let settled = false;
    let ws;
    const finish = (result, detail) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { ws.close(); } catch { /* noop */ }
      // 错误密钥令牌：握手阶段被非 101 拒绝时，undici 报 ERROR，归入 REJECTED。
      const normalized = expectReject && result === 'ERROR' && /non-101|network error/i.test(detail)
        ? 'REJECTED'
        : result;
      results.push({ label, result: normalized, detail });
      resolve();
    };
    const timer = setTimeout(() => finish('TIMEOUT', '等待信令消息超时'), timeoutMs);
    try {
      ws = new WebSocket(url);
    } catch (error) {
      return finish('ERROR', String(error));
    }
    ws.addEventListener('message', (ev) => {
      const data = ev.data;
      const len = typeof data === 'string'
        ? data.length
        : (data.byteLength ?? data.size ?? 0);
      finish('JOINED', `收到 ${len} 字节信令消息（JoinResponse）`);
    });
    ws.addEventListener('close', (ev) => {
      finish(expectReject ? 'REJECTED' : 'CLOSED', `code=${ev.code} reason=${ev.reason || '-'}`);
    });
    ws.addEventListener('error', (ev) => finish('ERROR', String(ev.message || ev.type || 'ws error')));
  });
}

async function main() {
  if (!apiKey || !apiSecret) {
    console.log('[SKIP] 未提供 LIVEKIT_KEY / LIVEKIT_SECRET，无法签发令牌。');
    process.exit(0);
  }

  // 1. 语音房：可发布令牌加入。
  await probe({
    label: '语音房 join（canPublish=true）',
    token: mintToken({ identity: 'check-voice-pub', room: 'zfvoice-check-voice', canPublish: true, canSubscribe: true }),
  });

  // 2. 直播房：主播令牌加入。
  await probe({
    label: '直播房主播 join（canPublish=true）',
    token: mintToken({ identity: 'check-live-pub', room: 'live-check-1', canPublish: true, canSubscribe: true }),
  });

  // 3. 直播房：观众令牌（canPublish=false）加入。
  await probe({
    label: '直播房观众 join（canPublish=false）',
    token: mintToken({ identity: 'check-live-viewer', room: 'live-check-1', canPublish: false, canSubscribe: true }),
  });

  // 4. 负例：用错误密钥签名的令牌，节点应拒绝（关闭连接）。
  await probe({
    label: '负例：错误密钥令牌应被拒绝',
    token: mintToken({ identity: 'check-bad', room: 'live-check-1', canPublish: true, canSubscribe: true, secret: 'wrong-secret-wrong-secret-wrong' }),
    expectReject: true,
  });

  let failed = false;
  for (const r of results) {
    const ok = r.result === 'JOINED' || (r.label.startsWith('负例') && r.result === 'REJECTED');
    if (!ok) failed = true;
    console.log(`[${ok ? 'OK' : 'FAIL'}] ${r.label}: ${r.result}（${r.detail}）`);
  }
  console.log('[NOTE] 媒体平面（音轨发布 / 远端订阅画面）未在本脚本覆盖：Node 无 WebRTC 运行时，需桌面客户端实跑确认。');
  process.exit(failed ? 1 : 0);
}

main().catch((error) => {
  console.error('[FATAL]', error);
  process.exit(1);
});
