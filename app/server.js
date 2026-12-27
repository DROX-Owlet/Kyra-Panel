import express from 'express';
import crypto from 'node:crypto';
import fs from 'node:fs';

const { PANEL_URL, CLIENT_KEY, APP_KEY, OWNER_PASSWORD = '', PORT = 6767, HTTPS } = process.env;
if (!PANEL_URL || !CLIENT_KEY || !APP_KEY || OWNER_PASSWORD.length < 12 || OWNER_PASSWORD.startsWith('change-this'))
  throw new Error('Fill .env (OWNER_PASSWORD: your own, 12+ chars)');

async function call(key, path, method = 'GET', body) {
  const r = await fetch(PANEL_URL.replace(/\/$/, '') + '/api/' + path, {
    method,
    headers: { Authorization: `Bearer ${key}`, Accept: 'Application/vnd.pterodactyl.v1+json', 'Content-Type': 'application/json' },
    body: body && JSON.stringify(body),
    signal: AbortSignal.timeout(15000),
  });
  if (!r.ok) throw Object.assign(new Error(`kyra-daemon error ${r.status}`), { status: 502 });
  return r.status === 204 ? { ok: true } : r.json();
}
const daemon = { client: (...a) => call(CLIENT_KEY, ...a), admin: (...a) => call(APP_KEY, ...a) };
const audit = (req, action) => fs.appendFileSync('audit.log', `${new Date().toISOString()} ${req.ip} ${action}\n`);

const app = express();
app.set('trust proxy', 'loopback');
app.use(express.json({ limit: '32kb' }), express.static('public'));

const sessions = new Map(), fails = new Map();
const hash = s => crypto.createHash('sha256').update(String(s)).digest();
app.post('/auth/login', (req, res) => {
  const f = fails.get(req.ip);
  if (f && f.n >= 5 && Date.now() < f.until) return res.status(429).json({ error: 'Too many tries, wait 15 min' });
  if (!crypto.timingSafeEqual(hash(req.body?.password), hash(OWNER_PASSWORD))) {
    fails.set(req.ip, { n: f && Date.now() < f.until ? f.n + 1 : 1, until: Date.now() + 9e5 });
    audit(req, 'login-failed');
    return res.status(401).json({ error: 'Wrong password' });
  }
  const token = crypto.randomBytes(32).toString('hex');
  sessions.set(token, Date.now() + 864e5);
  fails.delete(req.ip);
  res.cookie('kyra', token, { httpOnly: true, sameSite: 'strict', secure: HTTPS === '1', maxAge: 864e5 }).json({ ok: true });
});

app.use('/api', (req, res, next) => {
  const token = /(?:^|; )kyra=([a-f0-9]{64})/.exec(req.headers.cookie || '')?.[1];
  if (!(sessions.get(token) > Date.now())) return res.status(401).json({ error: 'Login required' });
  if (req.method !== 'GET') audit(req, `${req.method} ${req.originalUrl} ${JSON.stringify(req.body ?? {})}`);
  next();
});

const id = s => { if (!/^[a-z0-9-]+$/i.test(s)) throw Object.assign(new Error('Bad id'), { status: 400 }); return s; };
app.get('/api/servers', async (req, res) => res.json(await daemon.client('client?type=admin-all&per_page=100')));
app.get('/api/servers/:id/resources', async (req, res) => res.json(await daemon.client(`client/servers/${id(req.params.id)}/resources`)));
app.post('/api/servers/:id/power', async (req, res) => {
  const { signal } = req.body;
  if (!['start', 'stop', 'restart', 'kill'].includes(signal)) return res.status(400).json({ error: 'Bad signal' });
  res.json(await daemon.client(`client/servers/${id(req.params.id)}/power`, 'POST', { signal }));
});
app.post('/api/servers/:id/command', async (req, res) =>
  res.json(await daemon.client(`client/servers/${id(req.params.id)}/command`, 'POST', { command: String(req.body.command) })));
app.post('/api/admin/servers/:n/:action', async (req, res) => {
  if (!['suspend', 'unsuspend'].includes(req.params.action)) return res.sendStatus(404);
  res.json(await daemon.admin(`application/servers/${id(req.params.n)}/${req.params.action}`, 'POST'));
});
app.get('/api/admin/:type', async (req, res) => {
  if (!['users', 'nodes'].includes(req.params.type)) return res.sendStatus(404);
  res.json(await daemon.admin(`application/${req.params.type}?per_page=100`));
});

for (const file of fs.readdirSync('plugins').filter(f => f.endsWith('.js'))) {
  const plugin = await import(`./plugins/${file}`);
  plugin.default({ app, daemon });
  console.log('Plugin loaded:', file);
}

app.use((err, req, res, next) => res.status(err.status || 500).json({ error: err.status ? err.message : 'Server error' }));
app.listen(PORT, '127.0.0.1', () => console.log(`Kyra on :${PORT}`));
