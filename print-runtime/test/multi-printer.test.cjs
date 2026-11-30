'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { normalizeConfig, toWritableConfig, saveConfig } = require('../src/config');
const { createScheduler } = require('../src/scheduler');
const { createRuntime } = require('../src/runtime');
const { setTimeout: delay } = require('node:timers/promises');

const devices = [
  { printer: 'Photo_A', location: '左侧', autoPrint: true, printDpi: 1200, highPrintQuality: true },
  { printer: 'Photo_B', location: '右侧', autoPrint: true, printDpi: 360, highPrintQuality: false },
];

test('自动派单占用独立设备、队首优先，缺纸后在另一台续打并保留两个取片位置', async () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'multi-printer-'));
  const printPath = path.join(directory, 'print.cjs');
  const statusPath = path.join(directory, 'status.cjs');
  const paperOut = path.join(directory, 'paper-out');
  const printLog = path.join(directory, 'prints.log');
  fs.writeFileSync(printPath, String.raw`const fs = require('node:fs');
    const [printer, dpi, log] = process.argv.slice(2);
    fs.appendFileSync(log, printer+' '+dpi+'\n');
    console.log('request id is '+printer+'-42 (1 file(s))');`);
  fs.writeFileSync(statusPath, `const fs = require('node:fs');
    const [printer, jobId, paperOut] = process.argv.slice(2);
    const broken = printer === 'Photo_A' && fs.existsSync(paperOut);
    console.log(JSON.stringify({printerStatus:broken?'PaperOut':'Idle',
      jobs:jobId?[{id:Number(jobId),status:'Complete'}]:[]}));`);
  const makeJob = (id, itemCount) => ({ id, status: 'QUEUED', attempt: 1, cardTail: '123456',
    completedSheets: 0, totalSheets: itemCount, createdAt: '2026-11-27T00:00:00Z',
    items: Array.from({ length: itemCount }, (_, index) => ({ kind: 'SIZE_6', label: `照片 ${index + 1}`,
      copies: 1, fileUrl: `/print-agents/jobs/${id}/files/PHOTO/${index + 1}` })) });
  const jobs = [makeJob('101', 2), makeJob('102', 1), makeJob('103', 1)];
  const claimed = [];
  const reported = [];
  const snapshots = [];
  const logs = [];
  let reachedNextSheet;
  let thirdDone;
  let releaseA;
  const checkingA = new Promise(resolve => { reachedNextSheet = resolve; });
  const finishedB = new Promise(resolve => { thirdDone = resolve; });
  const aGate = new Promise(resolve => { releaseA = resolve; });
  const server = http.createServer(async (request, response) => {
    const [, , , , id, action] = request.url.split('/');
    const job = jobs.find(entry => entry.id === id);
    const json = data => {
      response.setHeader('Content-Type', 'application/json');
      response.end(JSON.stringify({ code: 200, data }));
    };
    if (request.url.endsWith('/claim') && request.method === 'POST') {
      const next = jobs.find(entry => entry.status === 'QUEUED');
      if (!next) return json(null);
      claimed.push(next.id);
      next.status = 'CLAIMED';
      return json(next);
    }
    if (job && action === 'files') {
      if (id === '101' && request.url.endsWith('/2') && !fs.existsSync(paperOut)) {
        reachedNextSheet();
        await aGate;
      }
      response.setHeader('Content-Type', 'image/jpeg');
      return response.end('isolated test image');
    }
    if (job && (action === 'preview' || action === 'recover')) return json(job);
    if (job && action === 'result') {
      const chunks = [];
      for await (const chunk of request) chunks.push(chunk);
      const result = JSON.parse(Buffer.concat(chunks));
      job.status = result.status;
      reported.push(job.id);
      json(job);
      if (job.id === '103') thirdDone();
      return;
    }
    if (request.url.includes('/jobs?')) {
      const filters = new URL(request.url, 'http://localhost').searchParams;
      const states = { UNPRINTED: 'QUEUED', PRINTED: 'PRINTED' };
      const list = jobs.filter(job => job.status === states[filters.get('printStatus')]);
      return json({ list, total: list.length, pageNum: 1, pageSize: 20 });
    }
    response.writeHead(500).end();
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const config = normalizeConfig({ base: `http://127.0.0.1:${server.address().port}/api`, token: 'test',
    photoPrinters: devices, printer: 'Photo_A', printerPollMs: 1, printerSettleMs: 1, printerSheetSettleMs: 1,
    command: [process.execPath, printPath, '{printer}', '{dpi}', printLog],
    statusCommand: [process.execPath, statusPath, '{printer}', '{jobId}', paperOut],
  }, { lockDir: directory });
  const scheduler = createScheduler({ config, includePrintIssues: true, log: line => logs.push(line), onStateChange: state => {
    snapshots.push(state.activePrintJobs.map(row => ({ id: row.id, printer: row.printer })));
  } });
  let cycle;
  let reloaded;
  try {
    assert.deepEqual(toWritableConfig(config).photoPrinters, devices);
    scheduler.start();
    scheduler.setAutoPrint(true);
    cycle = scheduler.runAutoPrintCycle();
    const timeout = AbortSignal.timeout(10000);
    await Promise.race([Promise.all([checkingA, finishedB]), new Promise((_, reject) => {
      timeout.addEventListener('abort', () => reject(new Error(`并行送打未在测试时间内完成：${logs.join('\n')}`)), { once: true });
    })]);
    assert.deepEqual(claimed, ['101', '102', '103']);
    assert.deepEqual(reported, ['102', '103']);
    assert(snapshots.some(rows => rows.length === 2
      && rows.some(row => row.id === '101' && row.printer === 'Photo_A')
      && rows.some(row => row.id === '102' && row.printer === 'Photo_B')));
    scheduler.setAutoPrint(false);
    fs.writeFileSync(paperOut, 'A 缺纸');
    releaseA();
    await cycle;

    const details = scheduler.recoveryDetails('101');
    assert.equal(details.originalPrinter, 'Photo_A');
    assert.deepEqual(details.sheets.map(sheet => sheet.state), ['DONE', 'READY']);
    await scheduler.recoverPrintJob('101', [1], 'Photo_B');
    assert.deepEqual(reported, ['102', '103', '101']);
    const prints = fs.readFileSync(printLog, 'utf8').trim().split('\n');
    assert.equal(prints.filter(line => line === 'Photo_A 1200').length, 1);
    assert.equal(prints.filter(line => line === 'Photo_B 360').length, 3);

    reloaded = createScheduler({ config, includePrintIssues: true, log() {} });
    const page = await reloaded.setJobQuery({ printStatus: 'PRINTED' });
    assert.deepEqual(page.list.find(job => job.id === '101').pickupLocations, [
      { printer: 'Photo_A', location: '左侧', sheets: 1 },
      { printer: 'Photo_B', location: '右侧', sheets: 1 },
    ]);
  } finally {
    scheduler.stop();
    reloaded?.stop();
    releaseA();
    await cycle?.catch(() => {});
    await new Promise(resolve => server.close(resolve));
    fs.rmSync(directory, { recursive: true, force: true });
  }
});

test('A 离线后恢复，B 仍在打印时 A 只领取下一单，关闭自动打印后停止领取', { timeout: 12000 }, async () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'printer-wake-'));
  const configPath = path.join(directory, 'config.json');
  const offline = path.join(directory, 'offline');
  fs.writeFileSync(offline, '');
  const jobs = ['1', '2', '3'].map(id => ({
    id, attempt: 1, status: 'QUEUED',
    items: [{ kind: 'SIZE_6', copies: 1, fileUrl: `/print-agents/jobs/${id}/files/PHOTO/1` }],
  }));
  const claims = [];
  let thirdAvailable = false;
  const submissions = path.join(directory, 'submissions.txt');
  let release;
  let downloading;
  const bWaiting = new Promise(resolve => { downloading = resolve; });
  const bRelease = new Promise(resolve => { release = resolve; });
  const server = http.createServer(async (request, response) => {
    const json = data => {
      response.setHeader('Content-Type', 'application/json');
      response.end(JSON.stringify({ code: 200, data }));
    };
    if (request.url.endsWith('/claim') && request.method === 'POST') {
      const job = jobs.find(entry => (entry.id !== '3' || thirdAvailable) && entry.status === 'QUEUED');
      if (!job) return json(null);
      job.status = 'CLAIMED';
      claims.push(job.id);
      return json(job);
    }
    const job = jobs.find(entry => request.url.includes(`/jobs/${entry.id}/`));
    if (job && request.url.includes('/files/')) {
      if (job.id === '1') {
        downloading();
        await bRelease;
      }
      response.setHeader('Content-Type', 'image/jpeg');
      return response.end('isolated test image');
    }
    if (job && request.url.endsWith('/result')) {
      const data = await Array.fromAsync(request);
      job.status = JSON.parse(Buffer.concat(data)).status;
      return json(job);
    }
    return json({ list: [], total: 0, pageNum: 1, pageSize: 20 });
  });
  let runtime;
  let cycle;
  const until = async predicate => {
    for (let attempt = 0; attempt < 120; attempt++) {
      if (predicate()) return;
      await delay(50);
    }
    assert.fail('恢复派单未达到预期状态');
  };
  try {
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    const config = normalizeConfig({
      base: `http://127.0.0.1:${server.address().port}/api`, token: 'test',
      printer: 'Photo_A', photoPrinters: devices, autoPrintMs: 300000,
      printerPollMs: 1, printerSettleMs: 1, printerSheetSettleMs: 1,
      command: [process.execPath, '-e', "require('node:fs').appendFileSync(process.argv[1], process.argv[2] + '\\n')",
        submissions, '{printer}'],
      statusCommand: [process.execPath, '-e',
        "const [file,p] = process.argv.slice(1); console.log(JSON.stringify({ printerStatus: p === 'Photo_A' && require('node:fs').existsSync(file) ? 'Offline' : 'Idle', jobs: [] }));",
        offline, '{printer}'],
    }, { configPath, lockDir: directory });
    saveConfig(config, configPath);
    runtime = await createRuntime({ configPath, lockDir: directory, skipLock: true, includePrintIssues: true,
      printerDiagnostics: true });
    runtime.start();
    runtime.setPrinterStatusVisible(true);
    await runtime.refreshPrinterStatus('Photo_A');
    runtime.scheduler.setAutoPrint(true);
    cycle = runtime.scheduler.runAutoPrintCycle();
    await Promise.race([bWaiting, delay(3000, null, { ref: false }).then(() => assert.fail('B 未开始打印'))]);
    assert.deepEqual(claims, ['1']);
    assert.equal(runtime.snapshot().state.printerStates.find(row => row.printer === 'Photo_A').status, 'offline');

    fs.unlinkSync(offline);
    // Re-entering the page performs an immediate poll. The regular dispatch interval is five minutes.
    runtime.setPrinterStatusVisible(false);
    runtime.setPrinterStatusVisible(true);
    await until(() => jobs[1].status === 'PRINTED');
    assert.deepEqual(claims, ['1', '2']);
    assert.equal(jobs[0].status, 'CLAIMED');
    assert.match(runtime.readPrinterDiagnostics(), /恢复派单检查/);

    runtime.scheduler.setAutoPrint(false);
    thirdAvailable = true;
    release();
    await cycle;
    assert.deepEqual(claims, ['1', '2']);
    assert.equal(jobs[2].status, 'QUEUED');
    assert.deepEqual(fs.readFileSync(submissions, 'utf8').trim().split('\n'), ['Photo_A', 'Photo_B']);
    runtime.stop();

    runtime = await createRuntime({ configPath, lockDir: directory, skipLock: true, printerDiagnostics: true });
    assert.match(runtime.readPrinterDiagnostics(), /恢复派单检查/);
  } finally {
    runtime?.stop();
    release();
    await cycle?.catch(() => {});
    await new Promise(resolve => server.close(resolve));
    fs.rmSync(directory, { recursive: true, force: true });
  }
});
