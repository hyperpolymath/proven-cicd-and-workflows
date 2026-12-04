// SPDX-License-Identifier: MPL-2.0
// Offline judgement. The caller supplies the digest admitted by its trusted
// producer, the expected subject/run, and the independent coverage policy.
import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {execFileSync} from 'node:child_process';

function requireThat(condition, reason) {
  if (!condition) throw new Error(reason);
}
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
const integer = value => Number.isSafeInteger(value) && value >= 0;
const canonical = file => typeof file === 'string' && !path.isAbsolute(file) &&
  file.split('/').every(part => part !== '' && part !== '.' && part !== '..' && !/[\x00-\x1f\\]/.test(part));

function readLcov(bytes, add) {
  let file = null, lines = new Map();
  for (const line of bytes.toString().split(/\r?\n/)) {
    if (line.startsWith('SF:')) {
      requireThat(file === null, 'unterminated LCOV record');
      file = line.slice(3);
    } else if (line.startsWith('DA:')) {
      const m = /^DA:([1-9]\d*),(\d+)(?:,[^,]+)?$/.exec(line);
      requireThat(file !== null && m && integer(+m[1]) && integer(+m[2]) && !lines.has(+m[1]), 'invalid LCOV line');
      lines.set(+m[1], +m[2]);
    } else if (line === 'end_of_record') {
      let last = 0;
      for (const number of lines.keys()) last = Math.max(last, number);
      add(file, lines.size, [...lines.values()].filter(n => n > 0).length, last);
      file = null; lines = new Map();
    }
  }
  requireThat(file === null, 'incomplete LCOV record');
}

function llvmLineBounds(file) {
  requireThat(Array.isArray(file.segments) && file.segments.length > 0, 'missing LLVM coverage positions');
  let last = 0;
  let end = 0;
  for (const [line, column, , hasCount] of file.segments) {
    requireThat(integer(line) && line > 0 && integer(column) && column > 0 && typeof hasCount === 'boolean',
      'invalid LLVM coverage position');
    if (hasCount) last = Math.max(last, line);
    // An uncounted boundary at the first column may end on the line after EOF.
    end = Math.max(end, line - (!hasCount && column === 1 ? 1 : 0));
  }
  requireThat(last > 0, 'LLVM report has no counted positions');
  return Math.max(last, end, file.summary.lines.count);
}

function linesByFile(bytes, language) {
  const files = new Map();
  function add(name, lines, hit, last = lines) {
    requireThat(canonical(name) && !files.has(name) && integer(lines) && lines > 0 &&
      integer(hit) && hit <= lines, 'invalid coverage record for ' + name);
    files.set(name, {lines, hit, last});
  }
  if (language === 'rust') {
    const llvm = JSON.parse(bytes);
    requireThat(llvm.type === 'llvm.coverage.json.export' && llvm.data.length === 1, 'expected LLVM coverage export');
    for (const file of llvm.data[0].files) {
      add(file.filename, file.summary.lines.count, file.summary.lines.covered, llvmLineBounds(file));
    }
  } else {
    readLcov(bytes, add);
  }
  return files;
}

function sourceTotals(workspace, commit, sources, files, id) {
  requireThat(files.size === sources.length, 'source denominator mismatch for ' + id);
  let lines = 0, hit = 0;
  for (const source of sources) {
    requireThat(files.has(source), 'unmeasured source ' + source);
    const entry = execFileSync('/usr/bin/git', ['--no-replace-objects', '-C', workspace, '--literal-pathspecs', 'ls-tree', '-z', commit, '--', source]).toString();
    requireThat(/^100(644|755) blob /.test(entry), 'source is absent from subject: ' + source);
    const blob = execFileSync('/usr/bin/git', ['--no-replace-objects', '-C', workspace, 'cat-file', 'blob', commit + ':' + source], {maxBuffer: 64 * 1024 * 1024});
    const physicalLines = blob.length === 0 ? 0 : blob.toString().split('\n').length - (blob.at(-1) === 10 ? 1 : 0);
    requireThat(files.get(source).last <= physicalLines, 'coverage extends beyond committed source ' + source);
    lines += files.get(source).lines; hit += files.get(source).hit;
  }
  return {lines, hit};
}

function judge([checkout, policyFile, repo, commit, run, admittedDigest]) {
  requireThat(/^[0-9a-f]{40}$/.test(commit) && /^[0-9a-f]{64}$/.test(admittedDigest) && repo && run,
    'usage: node coverage-judge.mjs CHECKOUT POLICY REPO SHA RUN_ID ADMITTED_SUMMARY_SHA256');
  const workspace = fs.realpathSync(checkout);
  function read(relative, expected) {
    requireThat(canonical(relative) && relative.startsWith('.proven-coverage/'), 'invalid report path');
    const file = path.join(workspace, relative);
    requireThat(fs.realpathSync(file) === file && fs.statSync(file).isFile(), 'indirect report path');
    const bytes = fs.readFileSync(file);
    requireThat(sha256(bytes) === expected, 'digest mismatch: ' + relative);
    return bytes;
  }
  const summary = JSON.parse(read('.proven-coverage/collect-report.json', admittedDigest));
  const policy = JSON.parse(fs.readFileSync(policyFile));
  const rows = summary.languages;
  requireThat(summary.schema === 'proven-cicd/coverage-collect-report/v1' && summary.repo === repo &&
    summary.commit === commit && summary.run_id === run, 'wrong collection subject or run');
  requireThat(Array.isArray(policy) && policy.length > 0 && Array.isArray(rows) &&
    policy.length === rows.length && rows.length === summary.workload_count, 'empty or incomplete workload denominator');
  const seen = new Set(), results = [];
  for (const target of policy) {
    const {language, root, sources} = target;
    const tools = {rust: 'cargo-llvm-cov', elixir: 'erlang-cover', js: 'c8'};
    requireThat(Object.hasOwn(tools, language) && (root === '.' || canonical(root)) &&
      Array.isArray(sources) && sources.length > 0 && new Set(sources).size === sources.length, 'invalid project policy');
    const id = language + ':' + root;
    const matches = rows.filter(row => row.language === language && row.root === root);
    requireThat(!seen.has(id) && matches.length === 1, 'duplicate or missing workload ' + id);
    seen.add(id);
    const row = matches[0];
    // Raw is mandatory. A null proven threshold is an explicit policy decision.
    for (const role of ['raw', 'proven']) {
      const threshold = target[role];
      if (role === 'proven' && threshold === null) continue;
      requireThat(integer(threshold) && threshold <= 100, 'invalid target for ' + role);
      const meta = JSON.parse(read(row[role] + '.meta.json', row[role + '_meta_sha256']));
      requireThat(meta.schema === 'hypatia.proven-coverage.report-meta/1' && meta.repo === repo &&
        meta.commit === commit && meta.run_id === run && meta.root === root && meta.role === role &&
        meta.tool === tools[language] && typeof meta.tool_version === 'string' && meta.tool_version &&
        typeof meta.toolchain === 'string' && meta.toolchain && meta.toolchain !== 'unknown' &&
        meta.tool_version !== 'unknown' && meta.exit_code === 0 && integer(meta.tests) && meta.tests > 0,
        'missing executed evidence for ' + id + ' ' + role);
      const files = linesByFile(read(row[role], meta.sha256), language);
      const {lines, hit} = sourceTotals(workspace, commit, sources, files, id);
      requireThat(Number.isSafeInteger(100 * lines) && hit * 100 >= threshold * lines, 'below target: ' + id + ' ' + role);
      results.push({language, root, role, tests: meta.tests, hit, lines, threshold});
    }
  }
  return {repo, commit, run, workloads: seen.size, results};
}

try { console.log(JSON.stringify(judge(process.argv.slice(2)))); }
catch (error) { console.error('coverage judgement refused: ' + error.message); process.exitCode = 1; }
