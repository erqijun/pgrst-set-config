// PostgREST 压测脚本（Node 18，无依赖）
// 用法: ANON_KEY=... node rds-loadtest.js <path> <并发> <秒数> <newconn|keepalive>
//   可选环境变量 LT_PORT 指定 rest 的端口，默认 18000
//   newconn   每个请求新建一条 TCP 连接
//   keepalive 复用连接
const http = require('http');

const path = process.argv[2];
const conc = parseInt(process.argv[3], 10);
const dur = parseInt(process.argv[4], 10);
const mode = process.argv[5];
const ANON = process.env.ANON_KEY;
const HOST = 'localhost';
const PORT = parseInt(process.env.LT_PORT || '18000', 10);

const keepAgent = mode === 'keepalive' ? new http.Agent({ keepAlive: true, maxSockets: Infinity }) : null;

function onceReq() {
  return new Promise((resolve) => {
    let done = false;
    const finish = (v) => { if (!done) { done = true; resolve(v); } };
    const req = http.request({
      host: HOST, port: PORT, path,
      agent: keepAgent || false,            // false = 每次请求新建连接
      headers: { apikey: ANON, Authorization: 'Bearer ' + ANON },
    }, (res) => {
      let bytes = 0;
      res.on('data', (c) => { bytes += c.length; });
      res.on('end', () => finish({ status: res.statusCode, bytes }));
      res.on('error', () => finish({ status: -1, bytes }));
    });
    req.on('error', () => finish({ status: -1, bytes: 0 }));
    req.setTimeout(30000, () => req.destroy(new Error('timeout')));
    req.end();
  });
}

async function main() {
  const lat = [];
  let errors = 0;
  const bad = {};
  let bytes = 0;
  const stopAt = Date.now() + dur * 1000;
  const cpu0 = process.cpuUsage();
  const t0 = process.hrtime.bigint();

  async function worker() {
    while (Date.now() < stopAt) {
      const s = process.hrtime.bigint();
      const r = await onceReq();
      lat.push(Number(process.hrtime.bigint() - s) / 1e6);
      if (r.status === 200) bytes += r.bytes;
      else if (r.status === -1) errors++;
      else bad[r.status] = (bad[r.status] || 0) + 1;
    }
  }
  await Promise.all(Array.from({ length: conc }, worker));

  const secs = Number(process.hrtime.bigint() - t0) / 1e9;
  const cpu = process.cpuUsage(cpu0);
  lat.sort((a, b) => a - b);
  const p = (q) => (lat.length ? lat[Math.min(lat.length - 1, Math.floor(lat.length * q))] : 0);
  console.log(JSON.stringify({
    path, conc, mode,
    requests: lat.length,
    seconds: +secs.toFixed(2),
    rps: +(lat.length / secs).toFixed(1),
    p50_ms: +p(0.5).toFixed(1),
    p95_ms: +p(0.95).toFixed(1),
    p99_ms: +p(0.99).toFixed(1),
    max_ms: +(lat[lat.length - 1] || 0).toFixed(1),
    errors,
    non200: bad,
    mb: +(bytes / 1048576).toFixed(1),
    nodeCpuCores: +((cpu.user + cpu.system) / 1e6 / secs).toFixed(2),
  }));
  if (keepAgent) keepAgent.destroy();
}

main();
