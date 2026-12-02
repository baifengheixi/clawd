#!/usr/bin/env node
// Sums Claude Code transcripts (~/.claude/projects/**/*.jsonl) into ~/.claude-glance/stats.json
// for the Claude Glance screensaver, plus a list of agent sessions that are running right now.
// Cost = API-list-price equivalent (an estimate, not your bill).
//
//   node collect.mjs            one pass, then exit
//   node collect.mjs --print    one pass and print the JSON
//   node collect.mjs --watch    stay running; tail new transcript lines every few seconds
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { windowStarts, windowsFor, projectName, workspaceName } from './lib.mjs';

const HOME = os.homedir();
const ROOT = path.join(process.env.CLAUDE_CONFIG_DIR || path.join(HOME, '.claude'), 'projects');
const OUT_DIR = path.join(HOME, '.claude-glance');
const TICK_MS = 4000;

// $ per million tokens: [input, output, cacheRead]. Cache writes: 5m = 1.25x input, 1h = 2x input.
const PRICES = [
  [/fable|mythos/, [10, 50, 0.25]],
  [/opus-5-5/, [4, 20, 0.2]],
  [/opus/, [5, 25, 0.5]],
  [/sonnet-4/, [3, 15, 0.3]],
  [/sonnet/, [2, 10, 0.2]],
  [/haiku-5/, [0.1, 0.5, 0.01]],
  [/haiku/, [1, 5, 0.1]],
];
const priceFor = (m) => (PRICES.find(([re]) => re.test(m)) || [null, [4, 20, 0.2]])[1];

function cost(model, u) {
  const [i, o, r] = priceFor(model);
  const c = u.cache_creation || {};
  const w1h = c.ephemeral_1h_input_tokens ?? 0;
  const w5m = c.ephemeral_5m_input_tokens ?? Math.max(0, (u.cache_creation_input_tokens || 0) - w1h);
  return ((u.input_tokens || 0) * i + (u.output_tokens || 0) * o + (u.cache_read_input_tokens || 0) * r
    + w5m * i * 1.25 + w1h * i * 2) / 1e6;
}

function* walk(dir) {
  let entries; try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of entries) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) yield* walk(p);
    else if (e.name.endsWith('.jsonl')) yield p;
  }
}

const dayKey = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const prettyProject = (dir) => dir.replace(/^-Users-[^-]+-/, '').replace(/^(Desktop|Documents|projects)-/g, '').replace(/^(projects)-/, '');
const IGNORE_LIVE = /claude-mem-observer/;   // memory worker, not a session the user started

// ---------------------------------------------------------------------------------------------
// State, built up incrementally as transcript files grow.

const files = new Map();     // path -> { offset, rest, session, agent }
const msgs = new Map();      // `${message.id}:${requestId}` -> usage record (first file that shows it wins)
const sessions = new Map();  // parent transcript path -> live info

/** Session key = the parent transcript file; subagent files live in <session>/subagents/. */
function locate(file) {
  const rel = path.relative(ROOT, file).split(path.sep);
  const projectDir = rel[0];
  if (rel.length >= 4 && rel[2] === 'subagents') {
    return { session: path.join(ROOT, projectDir, rel[1] + '.jsonl'), agent: file, projectDir };
  }
  return { session: file, agent: null, projectDir };
}

function sessionFor(key, projectDir) {
  let s = sessions.get(key);
  if (!s) {
    s = { key, projectDir, project: prettyProject(projectDir), cwd: null, title: null, prompt: null, model: null,
      last: 0, lastKind: null, action: null, pendingTool: null, turnStart: 0, entrypoint: null, agents: new Map() };
    sessions.set(key, s);
  }
  return s;
}

const short = (str, n) => { str = String(str ?? '').replace(/\s+/g, ' ').trim(); return str.length > n ? str.slice(0, n - 1) + '…' : str; };

/** One-line description of what a tool call is doing. */
function describe(tu) {
  const name = String(tu.name || '').replace(/^mcp__[^_]+(?:_[^_]+)*?__/, '');
  const i = tu.input || {};
  const base = (p) => (p ? path.basename(String(p)) : '');
  switch (tu.name) {
    case 'Bash': return `Bash: ${short(i.description || i.command, 60)}`;
    case 'Read': case 'Write': case 'Edit': case 'NotebookEdit': return `${tu.name} ${base(i.file_path || i.notebook_path)}`;
    case 'Grep': case 'Glob': return `${tu.name} ${short(i.pattern, 40)}`;
    case 'Agent': case 'Task': return `Agent: ${short(i.description, 50)}`;
    case 'WebFetch': case 'WebSearch': return `${tu.name} ${short(i.url || i.query, 50)}`;
    case 'AskUserQuestion': return 'Asking you a question';
    default: return name || 'tool';
  }
}

function ingest(file, line) {
  if (!line) return;
  let d; try { d = JSON.parse(line); } catch { return; }
  const f = files.get(file);
  const s = sessionFor(f.session, f.projectDir);

  // Usage, for cost totals.
  const m = d.message;
  if (m?.usage && d.timestamp && m.model && m.model !== '<synthetic>') {
    const k = `${m.id}:${d.requestId}`;
    if (!msgs.has(k)) msgs.set(k, { t: +new Date(d.timestamp), model: m.model, u: m.usage, session: f.session, project: s.project });
  }

  // Session metadata.
  if (d.type === 'ai-title' && d.aiTitle) s.title = d.aiTitle;
  if (d.type === 'custom-title' && d.customTitle) s.title = d.customTitle;
  if (d.type === 'last-prompt' && d.lastPrompt && !f.agent) s.prompt = d.lastPrompt;
  if (!d.timestamp || (d.type !== 'user' && d.type !== 'assistant')) return;

  const t = +new Date(d.timestamp);
  if (d.cwd && !f.agent) s.cwd = d.cwd;
  if (d.entrypoint && !f.agent) s.entrypoint = d.entrypoint;

  if (f.agent) {   // subagent activity only marks the agent as alive
    const a = s.agents.get(f.agent) || { last: 0 };
    a.last = Math.max(a.last, t);
    s.agents.set(f.agent, a);
    return;
  }
  if (t < s.last) return;
  s.last = t;
  const content = Array.isArray(m?.content) ? m.content : [];
  if (d.type === 'assistant') {
    if (m.model && m.model !== '<synthetic>') s.model = m.model;
    const tools = content.filter((c) => c.type === 'tool_use');
    if (tools.length) {
      const tu = tools[tools.length - 1];
      s.lastKind = 'tool'; s.action = describe(tu); s.pendingTool = tu.name;
    } else if (content.some((c) => c.type === 'text' || c.type === 'thinking')) {
      s.lastKind = m.stop_reason === 'end_turn' || m.stop_reason === 'stop_sequence' ? 'done' : 'thinking';
      if (s.lastKind === 'thinking') s.action = 'Thinking';
      s.pendingTool = null;
    }
  } else {
    const isResult = content.some((c) => c.type === 'tool_result');
    if (isResult) { s.lastKind = 'result'; s.pendingTool = null; }
    else if (!d.isMeta && !d.isCompactSummary) {   // a real prompt starts a new turn
      s.lastKind = 'prompt'; s.turnStart = t; s.action = 'Reading your message'; s.pendingTool = null;
      const text = typeof m?.content === 'string' ? m.content : content.find((c) => c.type === 'text')?.text;
      if (text && !text.startsWith('<')) s.prompt = text;
    }
  }
}

/** Read whatever was appended to each transcript since the last pass. */
function scan() {
  for (const file of walk(ROOT)) {
    let st; try { st = fs.statSync(file); } catch { continue; }
    let f = files.get(file);
    if (!f) { f = { offset: 0, rest: '', ...locate(file) }; files.set(file, f); }
    if (st.size < f.offset) { f.offset = 0; f.rest = ''; }   // file was rewritten
    if (st.size === f.offset) continue;
    const fd = fs.openSync(file, 'r');
    try {
      const CHUNK = 4 << 20;
      const buf = Buffer.alloc(CHUNK);
      while (f.offset < st.size) {
        const n = fs.readSync(fd, buf, 0, Math.min(CHUNK, st.size - f.offset), f.offset);
        if (n <= 0) break;
        f.offset += n;
        const lines = (f.rest + buf.toString('utf8', 0, n)).split('\n');
        f.rest = lines.pop();   // keep a partial last line for the next pass
        for (const line of lines) ingest(file, line);
      }
    } finally { fs.closeSync(fd); }
  }
  // Subagent finished flags.
  for (const s of sessions.values()) {
    for (const [agent, a] of s.agents) {
      try { a.finished = !!JSON.parse(fs.readFileSync(agent.replace(/\.jsonl$/, '.meta.json'), 'utf8')).finished; }
      catch { a.finished = undefined; }
    }
  }
}

// ---------------------------------------------------------------------------------------------
// Aggregates.

const activeMinutes = (stamps) => {   // sum gaps between API calls, ignoring gaps over 5 minutes
  stamps.sort((a, b) => a - b);
  let ms = 0;
  for (let i = 1; i < stamps.length; i++) { const g = stamps[i] - stamps[i - 1]; if (g < 300000) ms += g; }
  return Math.round(ms / 60000);
};

function liveSessions(now, perSession) {
  const out = [];
  for (const s of sessions.values()) {
    if (IGNORE_LIVE.test(s.projectDir) || !s.last) continue;
    const quiet = now - s.last;
    const agents = [...s.agents.values()].filter((a) => (a.finished === false && now - a.last < 30 * 60000)
      || (a.finished === undefined && now - a.last < 120000)).length;
    let status = null;
    if (s.pendingTool === 'AskUserQuestion' && quiet < 6 * 3600000) status = 'needs-you';
    else if (s.lastKind === 'done') status = agents && quiet < 30 * 60000 ? 'working' : null;
    else if (quiet < 3 * 60000) status = 'working';
    else if (s.lastKind === 'tool' && quiet < 30 * 60000) status = 'waiting';   // long tool or a permission prompt
    else if (agents && quiet < 30 * 60000) status = 'working';
    if (!status) continue;
    const c = perSession.get(s.key) || { total: 0, turn: 0, burn: 0 };
    out.push({
      project: s.cwd ? projectName(s.cwd) : s.project,   // the repository, so its worktrees group together
      workspace: workspaceName(s.cwd),                    // e.g. the worktree name, or null in the main checkout
      title: short(s.title || s.prompt || 'Untitled session', 80),
      model: s.model ? s.model.replace(/^claude-/, '').replace(/-\d{8}$/, '') : '',
      status, action: status === 'needs-you' ? 'Waiting for your answer' : s.action || '',
      since: new Date(s.turnStart || s.last).toISOString(), last: new Date(s.last).toISOString(),
      turnCost: +c.turn.toFixed(2), sessionCost: +c.total.toFixed(2), burn: +c.burn.toFixed(2), agents,
      app: s.entrypoint === 'cli' ? 'terminal' : s.entrypoint ? 'app' : '',
    });
  }
  const rank = { 'needs-you': 0, working: 1, waiting: 2 };
  return out.sort((a, b) => rank[a.status] - rank[b.status] || b.last.localeCompare(a.last));
}

function build() {
  const nowD = new Date(), now = +nowD;
  const today = new Date(nowD.getFullYear(), nowD.getMonth(), nowD.getDate());
  const starts = windowStarts(now);   // today = calendar day; week / month = rolling last 7 / 30 days
  const blank = () => ({ cost: 0, tokens: 0, output: 0, sessions: new Set(), stamps: [] });
  const P = { today: blank(), week: blank(), month: blank() };
  const daily = new Map(), models = new Map(), projects = new Map(), hours = new Array(24).fill(0);
  const perSession = new Map();
  let burn = 0;

  for (const { t, model, u, session, project } of msgs.values()) {
    const c = cost(model, u);
    const tok = (u.input_tokens || 0) + (u.output_tokens || 0) + (u.cache_read_input_tokens || 0) + (u.cache_creation_input_tokens || 0);
    const k = dayKey(new Date(t));
    daily.set(k, (daily.get(k) || 0) + c);
    for (const name of windowsFor(t, starts)) {
      const p = P[name];
      p.cost += c; p.tokens += tok; p.output += u.output_tokens || 0; p.sessions.add(session); p.stamps.push(t);
    }
    if (t >= starts.month) {
      const fam = model.replace(/^claude-/, '').replace(/-\d{8}$/, '');
      models.set(fam, (models.get(fam) || 0) + c);
      const cwd = sessions.get(session)?.cwd;
      const repo = cwd ? projectName(cwd) : project;   // worktrees of one repo count as one project
      projects.set(repo, (projects.get(repo) || 0) + c);
      hours[new Date(t).getHours()] += c;
    }
    const ps = perSession.get(session) || { total: 0, turn: 0, burn: 0 };
    ps.total += c;
    if (t >= (sessions.get(session)?.turnStart || Infinity)) ps.turn += c;
    if (now - t < 10 * 60000) { ps.burn += c; burn += c; }
    perSession.set(session, ps);
  }

  const last30 = [];
  for (let i = 29; i >= 0; i--) { const d = new Date(today); d.setDate(today.getDate() - i); last30.push(+(daily.get(dayKey(d)) || 0).toFixed(2)); }
  let streak = 0;
  for (let i = 0; i <= 3650; i++) {
    const d = new Date(today); d.setDate(today.getDate() - i);
    if (daily.get(dayKey(d))) streak++; else if (i > 0) break; // today may still be empty
  }
  const top = (m) => { const [name, v] = [...m].sort((a, b) => b[1] - a[1])[0] || ['—', 0]; const total = [...m.values()].reduce((a, b) => a + b, 0); return { name, share: total ? Math.round((v / total) * 100) : 0 }; };
  const peak = hours.indexOf(Math.max(...hours));
  const period = (p) => ({ cost: +p.cost.toFixed(2), tokens: p.tokens, output: p.output, sessions: p.sessions.size, activeMinutes: activeMinutes(p.stamps) });

  // Most recent activity anywhere, for the "nothing running" line.
  let lastAny = null;
  for (const s of sessions.values()) if (!IGNORE_LIVE.test(s.projectDir) && s.last && (!lastAny || s.last > lastAny.last)) lastAny = s;

  return {
    updated: nowD.toISOString(),
    today: period(P.today), week: period(P.week), month: period(P.month),
    last30, streak, topModel: top(models), topProject: top(projects),
    peakHour: hours[peak] ? peak : null,
    live: liveSessions(now, perSession),
    burn10m: +burn.toFixed(2),
    lastActivity: lastAny ? { at: new Date(lastAny.last).toISOString(), project: lastAny.cwd ? projectName(lastAny.cwd) : lastAny.project } : null,
  };
}

let lastJson = '';
function write(stats) {
  const json = JSON.stringify(stats, null, 1);
  const cmp = json.replace(/"updated": "[^"]*"/, '');
  if (cmp === lastJson) return;   // nothing changed; skip the disk write
  lastJson = cmp;
  fs.mkdirSync(OUT_DIR, { recursive: true });
  fs.writeFileSync(path.join(OUT_DIR, 'stats.json.tmp'), json);
  fs.renameSync(path.join(OUT_DIR, 'stats.json.tmp'), path.join(OUT_DIR, 'stats.json'));
}

scan();
const first = build();
write(first);
if (process.argv.includes('--print')) console.log(JSON.stringify(first, null, 1));
if (process.argv.includes('--watch')) {
  setInterval(() => {
    try { scan(); write(build()); } catch (e) { console.error(new Date().toISOString(), e); }
  }, TICK_MS);
}
