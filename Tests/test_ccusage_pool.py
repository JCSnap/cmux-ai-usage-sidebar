"""CLI boundary tests. Fake only npx and SSH; exercise real collection and merging."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

CLI = Path(__file__).resolve().parents[1] / 'bin' / 'ccusage-pool'


class PoolTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.home = root / 'home'
        self.home.mkdir()
        for name in ['.claude', '.claude-2', '.claude-3']:
            (self.home / name).mkdir()
        (self.home / '.claude-link').symlink_to(self.home / '.claude')
        self.env = dict(os.environ, HOME=str(self.home),
                        PATH=str(root) + os.pathsep + os.environ['PATH'])
        self.script(root / 'ssh', '''import os,sys
host=sys.argv[-2].split('@')[-1]
os.environ['TEST_HOST']=host
# Exercise the exact login-shell command, bypassing local shell profiles.
import shlex
command=shlex.split(sys.argv[-1])
assert command[:2] == (['zsh','-lc'] if host == 'devbox' else ['bash','-lc'])
os.execvp('bash',['bash','-c',command[2]])
''')
        self.script(root / 'npx', '''import json,os,sys,time
host=os.environ.get('TEST_HOST','laptop')
if host == os.environ.get('SLOW_HOST'): time.sleep(10)
if os.environ.get('FAIL_ALL') or host == os.environ.get('BAD_HOST'):
    print('SECRET must never escape'); sys.exit(1)
if os.environ.get('INVALID_JSON'):
    print('SECRET invalid json'); sys.exit(0)
if os.environ.get('PAYLOAD'):
    print(os.environ['PAYLOAD']); sys.exit(0)
assert sys.argv[1:5] == ['--yes','ccusage@latest',os.environ.get('MODE','daily'),'--json']
assert len(os.environ['CLAUDE_CONFIG_DIR'].split(',')) == 3
assert os.environ['DO_NOT_TRACK'] == '1'
cost={'laptop':1,'devbox':2,'devbox-cloud':3}[host]
mode=os.environ.get('MODE','daily')
period='2026-12' if mode == 'monthly' else '2026-12-01'
def agent(name, model):
    return {'agent':name,'modelBreakdowns':[{'modelName':model,'cost':cost,
        'inputTokens':10,'outputTokens':20,'cacheReadTokens':30,'cacheCreationTokens':40}]}
print(json.dumps({mode:[{'period':period,'agents':[agent('claude','opus'),agent('codex','gpt')]}]}))
''')

    def script(self, path, source):
        path.write_text('#!/usr/bin/env python3\n' + source)
        path.chmod(0o755)

    def run_cli(self, *args, **env):
        return subprocess.run([str(CLI), *args], env=dict(self.env, **env),
                              capture_output=True, text=True, timeout=8)

    def test_daily_merges_by_model_without_counting_unified_totals(self):
        result = self.run_cli('--json', '--since', '20261201')
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        row = report['sections']['claude']['rows'][0]
        self.assertEqual(row['date'], '2026-12-01')
        self.assertEqual(row['total']['cost'], 6)
        self.assertEqual(row['total']['totalTokens'], 300)
        self.assertEqual(row['hosts']['devbox']['cost'], 2)
        self.assertEqual(report['sections']['codex']['totals']['total']['cost'], 6)
        self.assertFalse(report['partial'])

    def test_monthly_and_human_cost_columns(self):
        result = self.run_cli('monthly', MODE='monthly')
        self.assertEqual(result.returncode, 0, result.stderr)
        for value in ['2026-12', 'laptop', 'devbox', 'cloud', 'Claude', 'Codex', '$6.00']:
            self.assertIn(value, result.stdout)

    def test_slow_host_is_missing_and_does_not_hold_other_results(self):
        started = time.monotonic()
        result = self.run_cli('--json', '--timeout', '1', SLOW_HOST='devbox')
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertTrue(report['partial'])
        self.assertEqual(report['hosts']['devbox']['status'], 'missing')
        self.assertEqual(report['sections']['claude']['totals']['total']['cost'], 4)

    def test_failure_suppresses_raw_output_and_preserves_other_hosts(self):
        result = self.run_cli('--json', BAD_HOST='devbox-cloud')
        self.assertNotIn('SECRET', result.stdout + result.stderr)
        report = json.loads(result.stdout)
        self.assertTrue(report['partial'])
        self.assertEqual(report['sections']['claude']['totals']['total']['cost'], 3)

    def test_merges_each_date_and_model_independently(self):
        def model(name, cost):
            return {'modelName': name, 'cost': cost, 'inputTokens': 7}
        payload = {'daily': [
            {'period': '2026-11-30', 'agents': [
                {'agent': 'claude', 'modelBreakdowns': [model('a', 1), model('b', 2)]},
                {'agent': 'unrelated', 'modelBreakdowns': [model('a', 999)]}]},
            {'period': '2026-12-01', 'agents': [
                {'agent': 'claude', 'modelBreakdowns': [model('a', 3)]}]}]}
        result = self.run_cli('--json', PAYLOAD=json.dumps(payload))
        report = json.loads(result.stdout)
        rows = report['sections']['claude']['rows']
        self.assertEqual([(r['date'], r['model'], r['total']['cost']) for r in rows],
                         [('2026-11-30', 'a', 3), ('2026-11-30', 'b', 6), ('2026-12-01', 'a', 9)])
        self.assertEqual(report['sections']['claude']['totals']['total']['cost'], 18)
        self.assertEqual(report['sections']['codex']['rows'], [])

    def test_all_hosts_missing_is_nonzero_and_human_output_marks_partial(self):
        result = self.run_cli(FAIL_ALL='1')
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout.count('MISSING'), 3)
        self.assertIn('PARTIAL', result.stdout)
        self.assertNotIn('SECRET', result.stdout + result.stderr)

    def test_invalid_upstream_json_is_missing_without_leaking_output(self):
        result = self.run_cli('--json', INVALID_JSON='1')
        self.assertEqual(result.returncode, 1)
        self.assertNotIn('SECRET', result.stdout + result.stderr)
        report = json.loads(result.stdout)
        self.assertTrue(report['partial'])
        self.assertTrue(all(h['status'] == 'missing' for h in report['hosts'].values()))

    def test_invalid_date_rejected_before_collection(self):
        result = self.run_cli('--since', '20260230')
        self.assertEqual(result.returncode, 2)
        self.assertIn('YYYYMMDD', result.stderr)


if __name__ == '__main__':
    unittest.main()
