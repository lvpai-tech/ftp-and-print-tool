'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const { spawn, spawnSync } = require('node:child_process');
const { once } = require('node:events');
const { setTimeout: delay } = require('node:timers/promises');
const readline = require('node:readline');

test('Flutter桥：打印服务已占用时报告占用，保留原锁且不显示锁路径', (t) => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'flutter-print-lock-'));
  const lock = require('../src/single-instance').acquireLock(path.join(temp, '.runtime'));
  t.after(() => { lock.release(); fs.rmSync(temp, { recursive: true, force: true }); });
  const child = spawnSync(process.execPath, [path.resolve(__dirname, '../src/flutter-bridge.cjs')], {
    env: { ...process.env, PRINT_AGENT_CONFIG: path.join(temp, 'config.json') },
    encoding: 'utf8', timeout: 5000, windowsHide: true,
  });
  assert.equal(child.status, 1);
  assert.equal(child.stderr, '');
  assert.deepEqual(JSON.parse(child.stdout), { event: 'startupError', code: 'ELOCKED' });
  assert.equal(Number(fs.readFileSync(lock.lockPath, 'utf8').split('\n')[0]), process.pid);
});

test('Flutter桥：上游包装进程保留管道时，工作台退出仍释放打印锁', async (t) => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'flutter-print-owner-'));
  const configPath = path.join(temp, 'config.json');
  const lockPath = path.join(temp, '.runtime', 'print-desktop.lock');
  const script = path.resolve(__dirname, '../src/flutter-bridge.cjs');
  const owner = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], {
    stdio: 'ignore', windowsHide: true,
  });
  const ownerExited = once(owner, 'exit');
  const child = spawn(process.execPath, [script], {
    env: { ...process.env, PRINT_AGENT_CONFIG: configPath, LVPAI_WORKSTATION_PID: String(owner.pid) },
    stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true,
  });
  const childExited = once(child, 'exit');
  const lines = readline.createInterface({ input: child.stdout });
  t.after(async () => {
    owner.kill();
    child.kill();
    await Promise.allSettled([ownerExited, childExited]);
    fs.rmSync(temp, { recursive: true, force: true });
  });
  const [first] = await once(lines, 'line', { signal: AbortSignal.timeout(5000) });
  assert.equal(JSON.parse(first).event, 'snapshot');
  assert.equal(Number(fs.readFileSync(lockPath, 'utf8').split('\n')[0]), child.pid);
  owner.kill();
  await ownerExited;
  assert.deepEqual(await Promise.race([
    childExited,
    delay(3000, '桥接进程未退出', { ref: false }),
  ]), [0, null]);
  assert.equal(fs.existsSync(lockPath), false);
  const next = spawnSync(process.execPath, [script], {
    env: { ...process.env, PRINT_AGENT_CONFIG: configPath },
    input: '{"id":1,"method":"shutdown","args":[]}\n',
    encoding: 'utf8', timeout: 5000, windowsHide: true,
  });
  assert.equal(next.status, 0);
  const [snapshot, response] = next.stdout.trim().split('\n').map(line => JSON.parse(line));
  assert.equal(snapshot.event, 'snapshot');
  assert.deepEqual(response, { id: 1, data: { stopped: true } });
  assert.equal(fs.existsSync(lockPath), false);
});

/** 使用真实子进程与本机受控协议服务验证桥接，不连接生产或打印机。 */
test('Flutter桥：设备授权校验、凭据不落配置、互斥与回写失败不重打', async (t) => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'flutter-print-test-'));
  const secret = 'ab'.repeat(32);
  const other = 'cd'.repeat(32);
  const firstId = '11111111-1111-4111-8111-111111111111';
  const secondId = '22222222-2222-4222-8222-222222222222';
  let beginCount = 0;
  let resultCount = 0;
  let failResult = true;
  let reportSecondResult;
  const secondResult = new Promise((resolve) => { reportSecondResult = resolve; });
  const scopedRemovals = [];
  const server = http.createServer((req, res) => {
    res.setHeader('Content-Type', 'application/json');
    const token = req.headers['x-print-agent-token'];
    if (token === other) {
      let data;
      if (req.url === '/print-agents/me') data = { scenicId: '2', scenicName: '第二景区' };
      else if (req.url === '/print-agents/photo-batches/stations') data = [{ id: '27' }];
      else if (req.url.startsWith('/print-agents/photo-batches/stations/27/split-preview?')) {
        const params = new URL(req.url, 'http://localhost').searchParams;
        assert.equal(req.method, 'GET');
        assert.equal(params.get('beforePhotoId'), '31');
        assert.equal(params.get('afterPhotoId'), '32');
        data = { managementOnly: true };
      }
      else if (req.url.startsWith('/print-agents/photo-batches/stations/27/moves?')) {
        assert.equal(req.method, 'POST');
        const params = new URL(req.url, 'http://localhost').searchParams;
        assert.equal(params.get('from'), '2026-11-23T16:00:00Z');
        let body = '';
        req.setEncoding('utf8');
        req.on('data', chunk => { body += chunk; });
        req.on('end', () => {
          const { photoId, targetPhotoId } = JSON.parse(body);
          res.end(JSON.stringify({ code: 200, data: { photoId, targetPhotoId } }));
        });
        return;
      }
      else if (req.url.startsWith('/print-agents/photo-batches/stations/27/removals?')) {
        assert.equal(req.method, 'POST');
        assert.equal(new URL(req.url, 'http://localhost').searchParams.get('to'), '2026-11-24T16:00:00Z');
        let body = '';
        req.setEncoding('utf8');
        req.on('data', chunk => { body += chunk; });
        req.on('end', () => {
          const { requestId, photos } = JSON.parse(body);
          assert.deepEqual(photos.map(photo => photo.photoId), ['31', '32']);
          res.end(JSON.stringify({ code: 200, data: { requestId, removedCount: photos.length } }));
        });
        return;
      }
      else if (req.url === '/print-agents/photo-batches/stations/27/photos/31/capture') {
        assert.equal(req.method, 'GET');
        data = { collected: true, cameraMake: 'Canon' };
      }
      else if (req.url === '/print-agents/photo-batches/stations/27/photos/31/removals') {
        let body = '';
        req.setEncoding('utf8');
        req.on('data', chunk => { body += chunk; });
        req.on('end', () => {
          const request = JSON.parse(body);
          scopedRemovals.push(request);
          res.end(JSON.stringify({ code: 200, data: { requestId: request.requestId, photoId: '31' } }));
        });
        return;
      } else { res.statusCode = 404; res.end('{}'); return; }
      res.end(JSON.stringify({ code: 200, data }));
      return;
    }
    if (token !== secret) {
      res.end(JSON.stringify({ code: 401, message: '密钥无效' })); return;
    }
    let data;
    if (req.url === '/print-agents/me') data = { scenicId: '1', scenicName: '隔离测试景区' };
    else if (req.url.startsWith('/print-agents/jobs?')) data = { list: [], total: 0 };
    else if (['/print-agents/jobs/9/begin', '/print-agents/jobs/10/begin'].includes(req.url)) {
      beginCount++;
      data = { id: req.url.split('/')[3], attempt: beginCount, target: 'PHOTOS',
        items: [{ kind: 'ORIGINAL', copies: 1, fileUrl: '/image' }] };
    } else if (req.url === '/print-agents/jobs/9/preview') {
      data = { id: '9', attempt: 1, status: 'CLAIMED', items: [{ kind: 'ORIGINAL', copies: 1, fileUrl: '/image' }] };
    } else if (req.url === '/print-agents/jobs/11/zip-manifest') {
      data = { id: '11', items: [{ kind: 'ORIGINAL', source: 'GATEWAY', url: '/print-agents/jobs/11/preview-files/PHOTO/3' }] };
    } else if (req.url === '/image' || req.url === '/print-agents/jobs/11/preview-files/PHOTO/3') {
      res.setHeader('Content-Type', 'image/jpeg'); res.end(Buffer.from([255, 216, 255, 217])); return;
    } else if (['/print-agents/jobs/9/result', '/print-agents/jobs/10/result'].includes(req.url)) {
      resultCount++;
      if (req.url === '/print-agents/jobs/10/result') {
        reportSecondResult(() => res.end(JSON.stringify({ code: 200, data: { status: 'PRINTED' } })));
        return;
      }
      res.end(JSON.stringify(failResult ? { code: 503, message: '受控回写失败' }
        : { code: 200, data: { status: 'PRINTED' } })); return;
    } else { res.statusCode = 404; res.end('{}'); return; }
    res.end(JSON.stringify({ code: 200, data }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const configPath = path.join(temp, 'config.json');
  const owner = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], {
    stdio: 'ignore', windowsHide: true,
  });
  const ownerExited = once(owner, 'exit');
  const child = spawn(process.execPath, [path.resolve(__dirname, '../src/flutter-bridge.cjs')], {
    env: { ...process.env, PRINT_AGENT_CONFIG: configPath,
      LVPAI_WORKSTATION_PID: String(owner.pid),
      PRINT_AGENT_BASE: `http://127.0.0.1:${server.address().port}` },
    stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true,
  });
  const exited = once(child, 'exit');
  t.after(async () => {
    owner.kill();
    child.kill();
    await Promise.allSettled([ownerExited, exited]);
    const closed = once(server, 'close');
    server.close();
    server.closeAllConnections();
    await closed;
    fs.rmSync(temp, { recursive: true, force: true });
  });
  const pending = new Map(); let sequence = 0; let wire = '';
  const zipEvents = [];
  let reportStopped;
  const stopped = new Promise((resolve) => { reportStopped = resolve; });
  readline.createInterface({ input: child.stdout }).on('line', (line) => {
    wire += line;
    const response = JSON.parse(line);
    if (response.event === 'snapshot' && response.data.state.phase === 'stopped') reportStopped();
    if (response.event === 'zipProgress') {
      zipEvents.push(response);
      return;
    }
    if (response.id != null) { pending.get(response.id)?.(response); pending.delete(response.id); }
  });
  const call = (method, ...args) => new Promise((resolve) => {
    const id = ++sequence; pending.set(id, resolve);
    child.stdin.write(`${JSON.stringify({ id, method, args })}\n`);
  });
  assert.equal((await call('snapshot')).data.configured, false);
  await call('initialize', {});
  assert.match((await call('installPrintAuthorization', { id: firstId, token: 'bad' })).error, /凭据无效/);
  assert.match((await call('installPrintAuthorization', { id: firstId, token: secret, scenicId: '2' })).error, /不一致/);
  assert.equal(fs.existsSync(configPath), false);
  const marker = path.join(temp, 'submitted');
  fs.writeFileSync(configPath, JSON.stringify({
    statusCommand: null, resultRetries: 1, command: [process.execPath, '-e',
      'require("node:fs").appendFileSync(process.argv[1], process.env.LVPAI_PRINT_DPI + ":" + process.env.LVPAI_PRINT_HIGH_QUALITY + "\\n");setTimeout(()=>{},200)', marker],
    printers: { SIZE_6: '旧照片打印机', COVER: '旧开头片打印机' },
    token: 'retired-shared-token',
  }));
  const configured = await call('installPrintAuthorization', { id: firstId, token: secret, scenicId: '1' });
  assert.equal(configured.data.configured, true);
  assert.equal(configured.data.config.token, '[已配置]');
  assert.equal(configured.data.config.printDpi, 300);
  assert.equal(configured.data.config.highPrintQuality, false);
  assert.equal(configured.data.config.printer, '');
  assert.equal(configured.data.config.printerSelectionRequired, true);
  assert.equal(configured.data.state.autoPrint, false);
  assert.match((await call('autoPrint', true)).error, /请先在打印设置/);
  assert.match((await call('printJobs', ['9'])).error, /请先在打印设置/);
  assert.equal(beginCount, 0);
  assert.match((await call('installPrintAuthorization', { id: secondId, token: other, scenicId: '1' })).error, /不属于/);
  const added = await call('installPrintAuthorization', { id: secondId, token: other, scenicId: '2' });
  const second = added.data.config.scenicProfiles.find(profile => profile.scenicIds.includes('2'));
  const scope = { profileId: second.id, scenicId: '2' };
  assert.match((await call('listBatchStations', { ...scope, scenicId: '1' })).error, /档案已变更/);
  assert.deepEqual((await call('listBatchStations', scope)).data, [{ id: '27' }]);
  const range = { stationId: '27', from: '2026-11-23T16:00:00Z', to: '2026-11-24T16:00:00Z' };
  assert.deepEqual((await call('previewPhotoBatchSplit', { ...range, beforePhotoId: '31', afterPhotoId: '32' }, scope)).data,
    { managementOnly: true });
  const move = { photoId: '31', targetPhotoId: '32', revision: 0, targetRevision: 0 };
  assert.match((await call('movePhotoBatchPhoto', range, move, { ...scope, scenicId: '1' })).error, /档案已变更/);
  assert.deepEqual((await call('movePhotoBatchPhoto', range, move, scope)).data, { photoId: '31', targetPhotoId: '32' });
  assert.deepEqual((await call('getBatchPhotoCapture', '27', '31', scope)).data,
    { collected: true, cameraMake: 'Canon' });
  assert.match((await call('getBatchPhotoCapture', '27', '31', { ...scope, scenicId: '1' })).error, /档案已变更/);
  const removal = { requestId: 'local-removal-test', revision: 2 };
  assert.deepEqual((await call('removeBatchPhoto', '27', '31', removal, scope)).data,
    { requestId: removal.requestId, photoId: '31' });
  assert.deepEqual(scopedRemovals, [removal]);
  const group = { requestId: 'local-group-removal-test', photos: [{ photoId: '31', revision: 0 },
    { photoId: '32', revision: 2 }] };
  assert.match((await call('removePhotoBatch', range, group, { ...scope, scenicId: '1' })).error, /档案已变更/);
  assert.deepEqual((await call('removePhotoBatch', range, group, scope)).data,
    { requestId: group.requestId, removedCount: 2 });
  assert.equal((await call('snapshot')).data.config.activeScenicProfileId, firstId);
  assert.equal(wire.includes(other), false);
  assert.match((await call('__proto__')).error, /不支持/);
  const settings = await call('saveConfig', { printDpi: 360, printer: '受控打印机', highPrintQuality: true });
  const saved = fs.readFileSync(configPath, 'utf8');
  assert.equal(saved.includes(secret) || saved.includes(other) || saved.includes('retired-shared-token'), false);
  assert.equal(Object.hasOwn(JSON.parse(saved), 'token'), false);
  assert.equal(Object.hasOwn(JSON.parse(saved), 'printers'), false);
  assert.equal(JSON.parse(saved).printer, '受控打印机');
  assert.equal(settings.data.config.printDpi, 360);
  assert.equal(settings.data.config.highPrintQuality, true);
  assert.equal(JSON.parse(saved).highPrintQuality, true);
  assert.match((await call('saveConfig', { highPrintQuality: 'true' })).error, /高画质设置无效/);
  assert.equal(JSON.parse(fs.readFileSync(configPath, 'utf8')).printDpi, 360);
  assert.match((await call('saveConfig', { printDpi: 300.5 })).error, /72–1200/);
  assert.equal((await call('snapshot')).data.config.printDpi, 360);
  const zipPath = path.join(temp, 'print-11.zip');
  const zip = await call('downloadJobZip', '11', zipPath);
  assert.deepEqual(zip.data, { jobId: '11', count: 1, path: zipPath });
  assert.deepEqual(zipEvents, [
    { completed: 0, total: 1, saving: false },
    { completed: 1, total: 1, saving: false },
    { completed: 1, total: 1, saving: true },
  ].map(data => ({ event: 'zipProgress', id: zip.id, data })));
  const printing = call('printJobs', ['9']);
  // 同一管道紧接着发修改请求，必须拒绝并保持原配置。
  const concurrent = await call('saveConfig', { printer: '禁止生效' });
  assert.match(concurrent.error, /任务处理中/);
  const result = await printing;
  assert.equal(beginCount, 1);
  assert.equal(resultCount, 2); // 原回写及刷新时的结果补传，均无再次送打。
  assert.equal(fs.readFileSync(marker, 'utf8'), '360:1\n');
  assert.match(JSON.stringify(result), /回写失败/);
  assert.equal(wire.includes(secret), false);
  assert.equal((await call('snapshot')).data.config.printer, '受控打印机');
  assert.match((await call('printJobs', ['9'])).error, /中断记录/);
  failResult = false;
  assert.equal((await call('recoverPrintJob', '9', [])).data.state.recoveryJobs.length, 0);
  assert.equal(fs.readFileSync(marker, 'utf8'), '360:1\n');
  // 工作台退出、输入仍被启动器持有时，锁必须保留到当前回写结束。
  void call('printJobs', ['10']);
  const completeResult = await Promise.race([secondResult, delay(5000, null, { ref: false })]);
  assert.equal(typeof completeResult, 'function', '应收到第二张工单的回写请求');
  assert.equal(beginCount, 2);
  assert.equal((await call('pauseForExit')).data.state.autoPrint, false);
  assert.match((await call('printJobs', ['9'])).error, /已停止接受新任务/);
  assert.equal(fs.existsSync(path.join(temp, '.runtime/print-desktop.lock')), true);
  owner.kill();
  await ownerExited;
  await Promise.race([stopped, delay(3000, null, { ref: false }).then(() => assert.fail('内核未停止接单'))]);
  assert.equal(fs.existsSync(path.join(temp, '.runtime/print-desktop.lock')), true);
  child.stdout.destroy();
  completeResult();
  assert.deepEqual(await Promise.race([exited, delay(5000, '桥接进程未退出', { ref: false })]), [0, null]);
  assert.equal(resultCount, 4);
  assert.equal(fs.readFileSync(marker, 'utf8'), '360:1\n360:1\n');
  assert.equal(fs.existsSync(path.join(temp, '.runtime/print-desktop.lock')), false);
});
