// Run: node --test claude-glance/test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { windowStarts, windowsFor, repoRoot, projectName, workspaceName, DAY_MS } from '../lib.mjs';

// ---- Cost windows --------------------------------------------------------------------------

test('last 30 days does not reset on the 1st of the month', () => {
  const now = +new Date(2026, 11, 1, 11, 20);           // Tue 1 Dec, 11:20 local
  const s = windowStarts(now);
  const nov20 = +new Date(2026, 10, 20, 9, 0);          // last month, 11 days ago
  const nov30 = +new Date(2026, 10, 30, 23, 0);         // yesterday
  assert.ok(windowsFor(nov20, s).includes('month'), 'Nov 20 is within the last 30 days');
  assert.ok(windowsFor(nov30, s).includes('month'));
  assert.ok(!windowsFor(nov30, s).includes('today'));
  assert.deepEqual(windowsFor(now - 60000, s), ['today', 'week', 'month']);
});

test('last 30 days boundary is exactly now minus 30 days', () => {
  const now = +new Date(2026, 11, 1, 11, 20);
  const s = windowStarts(now);
  assert.equal(s.month, now - 30 * DAY_MS);
  assert.ok(windowsFor(now - 30 * DAY_MS, s).includes('month'));
  assert.ok(!windowsFor(now - 30 * DAY_MS - 1, s).includes('month'));
  assert.ok(!windowsFor(+new Date(2026, 9, 31, 12, 0), s).includes('month'), 'Oct 31 is older than 30 days');
});

test('last 7 days is rolling, not a Monday-start calendar week', () => {
  const now = +new Date(2026, 11, 1, 11, 20);            // a Tuesday
  const s = windowStarts(now);
  const sat = +new Date(2026, 10, 28, 15, 0);           // previous Saturday: outside a Mon-start week
  assert.ok(windowsFor(sat, s).includes('week'));
  assert.equal(s.week, now - 7 * DAY_MS);
  assert.ok(!windowsFor(now - 7 * DAY_MS - 1, s).includes('week'));
});

test('today is still the calendar day', () => {
  const now = +new Date(2026, 11, 1, 11, 20);
  const s = windowStarts(now);
  assert.equal(s.today, +new Date(2026, 11, 1));
  assert.ok(!windowsFor(+new Date(2026, 10, 30, 23, 59), s).includes('today'));
});

// ---- Project grouping ----------------------------------------------------------------------

test('known worktree layouts resolve to their repo without git', () => {
  const opts = { useGit: false };
  for (const [cwd, project, ws] of [
    ['/Users/me/code/shop/.claude/worktrees/alpha', 'shop', 'alpha'],
    ['/Users/me/code/shop/.claude/worktrees/beta/src', 'shop', 'beta'],
    ['/Users/me/code/shop/.orca/worktrees/gamma', 'shop', 'gamma'],
    ['/Users/me/code/shop/.worktrees/delta', 'shop', 'delta'],
    ['/Users/me/orca/workspaces/shop/epsilon', 'shop', 'epsilon'],
    ['/Users/me/code/shop', 'shop', null],
  ]) {
    assert.equal(projectName(cwd, opts), project, cwd);
    assert.equal(workspaceName(cwd, opts), ws, cwd);
  }
});

const sh = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], { stdio: 'ignore' });

test('two git worktrees of one repo count as one project', () => {
  const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'glance-')));
  try {
    const repo = path.join(tmp, 'shop');
    fs.mkdirSync(repo);
    sh(repo, 'init', '-q');
    sh(repo, '-c', 'user.name=t', '-c', 'user.email=t@example.com', 'commit', '-q', '--allow-empty', '-m', 'init');
    // One worktree in the .claude/worktrees layout, one somewhere unrelated (resolved through git).
    const a = path.join(repo, '.claude', 'worktrees', 'alpha');
    const b = path.join(tmp, 'elsewhere', 'beta');
    sh(repo, 'worktree', 'add', '-q', '-b', 'alpha', a);
    sh(repo, 'worktree', 'add', '-q', '-b', 'beta', b);
    fs.mkdirSync(path.join(repo, 'src'));

    assert.equal(repoRoot(b), repo);
    assert.equal(repoRoot(path.join(repo, 'src')), repo);
    const live = [a, b].map((cwd) => ({ project: projectName(cwd), workspace: workspaceName(cwd) }));
    assert.deepEqual(live, [{ project: 'shop', workspace: 'alpha' }, { project: 'shop', workspace: 'beta' }]);
    assert.equal(new Set(live.map((l) => l.project)).size, 1, '2 worktrees of one repo => 1 project');
    assert.equal(workspaceName(repo), null);
    assert.equal(workspaceName(path.join(repo, 'src')), null);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('a directory that is not a git repo keeps its own name', () => {
  const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'glance-')));
  try {
    const dir = path.join(tmp, 'notes');
    fs.mkdirSync(dir);
    assert.equal(projectName(dir), 'notes');
    assert.equal(projectName('/no/such/dir/anymore'), 'anymore');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
