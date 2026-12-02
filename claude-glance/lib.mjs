// Pure helpers for collect.mjs, kept separate so they can be tested without scanning transcripts.
import path from 'node:path';
import { execFileSync } from 'node:child_process';

export const DAY_MS = 86400000;

/**
 * Start (ms) of each cost window. "today" is the calendar day; the other two are rolling, so they
 * never drop to zero on a Monday or on the 1st of the month. JSON keys stay `week` / `month` so an
 * older screensaver build can still decode the file.
 */
export function windowStarts(now) {
  const n = new Date(now);
  return {
    today: +new Date(n.getFullYear(), n.getMonth(), n.getDate()),
    week: +n - 7 * DAY_MS,
    month: +n - 30 * DAY_MS,
  };
}

/** Names of the windows a timestamp falls in. */
export const windowsFor = (t, starts) => Object.keys(starts).filter((k) => t >= starts[k]);

// Worktree layouts we can recognise from the path alone (also works after the worktree is deleted):
//   <repo>/.claude/worktrees/<name>   <repo>/.orca/worktrees/<name>   <repo>/.worktrees/<name>
//   ~/orca/workspaces/<repo>/<name>
const WORKTREE_PATTERNS = [
  /^(.+?)\/(?:\.claude|\.orca)\/worktrees\/[^/]+(?:\/.*)?$/,
  /^(.+?)\/\.worktrees\/[^/]+(?:\/.*)?$/,
  /^(.*\/orca\/workspaces\/[^/]+)\/[^/]+(?:\/.*)?$/,
];

function gitRoot(cwd) {
  const git = (...args) => execFileSync('git', ['-C', cwd, 'rev-parse', '--path-format=absolute', ...args],
    { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 2000 }).trim();
  try {
    const common = git('--git-common-dir');      // shared by every worktree of a repo
    if (path.basename(common) === '.git') return path.dirname(common);
    if (common.endsWith('.git') && !common.includes(`${path.sep}.git${path.sep}`)) return common.slice(0, -4); // bare repo
    return git('--show-toplevel');               // submodule or unusual layout
  } catch { return null; }
}

const rootCache = new Map();

/** The main repository a working directory belongs to, so worktrees of one repo count as one project. */
export function repoRoot(cwd, { useGit = true } = {}) {
  if (!cwd) return cwd;
  const key = `${useGit}:${cwd}`;
  if (rootCache.has(key)) return rootCache.get(key);
  const clean = cwd.replace(/\/+$/, '');
  let root = null;
  for (const re of WORKTREE_PATTERNS) { const m = clean.match(re); if (m) { root = m[1]; break; } }
  if (!root && useGit) root = gitRoot(clean);
  root = root || clean;
  rootCache.set(key, root);
  return root;
}

/** Display name of the project (repository) for a working directory. */
export const projectName = (cwd, opts) => path.basename(repoRoot(cwd, opts));

/** Name of the worktree/workspace a session runs in, or null when it runs in the main checkout. */
export function workspaceName(cwd, opts) {
  if (!cwd) return null;
  const clean = cwd.replace(/\/+$/, '');
  for (const re of WORKTREE_PATTERNS) {
    const m = clean.match(re);
    if (m) return clean.slice(m[1].length + 1).split('/').find((p) => p && !p.startsWith('.') && p !== 'worktrees') || null;
  }
  const root = repoRoot(cwd, opts);
  return clean === root || clean.startsWith(root + '/') ? null : path.basename(clean);   // git worktree elsewhere
}
