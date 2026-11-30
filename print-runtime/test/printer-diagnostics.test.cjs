'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createPrinterDiagnostics, formatPrinterDiagnostic } = require('../src/printer-diagnostics');

test('诊断跨重启读回，隔离损坏尾行并淘汰超过 7 天的记录', t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'printer-diagnostic-test-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  let now = Date.parse('2026-11-20T01:00:00Z');
  const journal = createPrinterDiagnostics(directory, () => now);
  journal.append({ printer: '旧队列', status: 'offline' });
  now = Date.parse('2026-11-27T02:00:00Z');
  journal.append({
    printer: 'Epson', action: '状态变化', status: 'offline', reasonCode: 'Offline',
    driver: 'EPSON L8050 Series', portType: 'WSD', reportedFlags: 'Offline', elapsedMs: 26,
    documentName: '顾客照片', token: 'example-secret', path: 'example-path',
  });
  const files = path.join(directory, 'printer-diagnostics');
  const current = fs.readdirSync(files).find(file => file.startsWith('2026-11-27'));
  fs.appendFileSync(path.join(files, current), '{"partial":');
  now += 60_000;
  journal.append({ printer: 'Epson', action: '手动检测', status: 'ready', reportedFlags: 'Normal' });
  const history = createPrinterDiagnostics(directory, () => now).recent();
  assert.deepEqual(history.map(event => event.status), ['offline', 'ready']);
  assert.match(formatPrinterDiagnostic(history[0]), /Offline.*26 ms.*EPSON L8050 Series.*WSD/);
  assert.doesNotMatch(fs.readFileSync(path.join(files, current), 'utf8'), /顾客照片|example-secret|example-path/);
  now += 8 * 24 * 60 * 60 * 1000;
  assert.deepEqual(journal.recent(), []);
  assert.deepEqual(fs.readdirSync(files), []);
});
