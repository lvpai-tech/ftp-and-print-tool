'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { createRuntime } = require('../src/runtime');
const { buildStoreZip } = require('../src/zip-store.cjs');

async function zipFixture(t, handler) {
  const server = http.createServer(handler);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise((resolve) => {
    server.close(resolve);
    server.closeAllConnections();
  }));

  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'print-zip-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const configPath = path.join(directory, 'config.json');
  fs.writeFileSync(configPath, JSON.stringify({
    token: 'test-print-token',
    command: [process.execPath, '-e', 'process.exit(0)'],
  }));
  const runtime = await createRuntime({
    configPath, skipLock: true, forceManualStart: true,
  });
  t.after(() => runtime.stop());
  runtime.runtime.getConfig().base = `http://127.0.0.1:${server.address().port}`;
  return { runtime, targetPath: path.join(directory, 'print-599.zip') };
}

test('ZIP 图片响应中途停住时超时报错，保留目标文件并可重试', async (t) => {
  const cover = Buffer.from('ffd8ffe10000ffd9', 'hex');
  const photo = Buffer.from('ffd8ffe20000ffd9', 'hex');
  const previewRoute = '/print-agents/jobs/599/zip-manifest';
  const coverRoute = '/print-agents/jobs/599/preview-files/COVER/1';
  const photoRoute = '/print-agents/jobs/599/preview-files/PHOTO/2';
  const stalledResponse = new AbortController();
  let stall = true;
  const routes = [];
  const { runtime, targetPath } = await zipFixture(t, (request, response) => {
    routes.push(request.url);
    if (request.url === previewRoute) {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ code: 200, data: { id: '599', items: [
        { kind: 'COVER', source: 'GATEWAY', url: coverRoute },
        { kind: 'ORIGINAL', source: 'GATEWAY', url: photoRoute },
      ] } }));
    } else if (request.url === coverRoute || request.url === photoRoute) {
      response.writeHead(200, { 'Content-Type': 'image/jpeg' });
      if (request.url === photoRoute && stall) {
        response.write(photo.subarray(0, 4));
        const abort = setTimeout(() => stalledResponse.abort(), 30);
        const release = setTimeout(() => response.end(photo.subarray(4)), 500);
        response.once('close', () => {
          clearTimeout(abort);
          clearTimeout(release);
        });
      } else {
        response.end(request.url === coverRoute ? cover : photo);
      }
    } else {
      response.writeHead(404).end();
    }
  });
  fs.writeFileSync(targetPath, 'existing file');
  const deadline = t.mock.method(AbortSignal, 'timeout', () => stalledResponse.signal);
  await assert.rejects(runtime.downloadJobZip('599', targetPath), /下载 ZIP 超时/);
  assert.equal(routes.length, 3);
  assert.equal(routes[0], previewRoute);
  assert.deepEqual(new Set(routes.slice(1)), new Set([coverRoute, photoRoute]));
  assert.equal(fs.readFileSync(targetPath, 'utf8'), 'existing file');
  deadline.mock.restore();

  stall = false;
  assert.deepEqual(await runtime.downloadJobZip('599', targetPath),
    { jobId: '599', count: 2, path: targetPath });
  assert.deepEqual(fs.readFileSync(targetPath), buildStoreZip([
    { name: '01-COVER.jpg', data: cover },
    { name: '02-ORIGINAL.jpg', data: photo },
  ]));
});

test('ZIP 最多并发六张、空闲时立即补位，并按工单顺序打包', { timeout: 5000 }, async (t) => {
  const previewRoute = '/print-agents/jobs/599/zip-manifest';
  const imagePaths = Array.from({ length: 7 }, (_, index) => `/print-agents/jobs/599/preview-files/PHOTO/${index + 1}`);
  const images = imagePaths.map((_, index) => Buffer.from([0xff, 0xd8, 0xff, index, 0xff, 0xd9]));
  const firstRequests = new Map();
  const hits = imagePaths.map(() => 0);
  const progress = [];
  let active = 0;
  let peak = 0;
  const { runtime, targetPath } = await zipFixture(t, (request, response) => {
    if (request.url === previewRoute) {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ code: 200, data: { id: '599',
        items: imagePaths.map(url => ({ kind: 'ORIGINAL', source: 'GATEWAY', url })),
      } }));
      return;
    }
    const index = imagePaths.indexOf(request.url);
    if (index < 0) {
      response.writeHead(404).end();
      return;
    }
    hits[index] += 1;
    active += 1;
    peak = Math.max(peak, active);
    response.once('close', () => { active -= 1; });
    const sendImage = () => response.writeHead(200, { 'Content-Type': 'image/jpeg' }).end(images[index]);

    if (index < 6 && hits[index] === 1) {
      firstRequests.set(index, index === 1 ? () => response.writeHead(503).end() : sendImage);
      if (firstRequests.size === 6) firstRequests.get(1)();
      return;
    }
    sendImage();
    if (index === 6) {
      for (const [held, respond] of firstRequests) {
        if (held !== 1) respond();
      }
    }
  });

  const result = await runtime.downloadJobZip('599', targetPath, entry => progress.push(entry));
  assert.deepEqual(result, { jobId: '599', count: 7, path: targetPath });
  assert.equal(peak, 6);
  assert.deepEqual(hits, [1, 2, 1, 1, 1, 1, 1]);
  assert.deepEqual(progress, [
    ...[0, 1, 2, 3, 4, 5, 6, 7].map(completed => ({ completed, total: 7, saving: false })),
    { completed: 7, total: 7, saving: true },
  ]);
  assert.deepEqual(fs.readFileSync(targetPath), buildStoreZip(
    images.map((data, index) => ({ name: `0${index + 1}-ORIGINAL.jpg`, data })),
  ));
});

test('ZIP 原图持续到达时可以超过单张空闲时限，停滞才单张重试', { timeout: 5000 }, async (t) => {
  const imageRoute = 'https://example.cos.ap-guangzhou.myqcloud.com/photo.jpg?signature=test';
  const image = Buffer.from('ffd8ffe10000ffd9', 'hex');
  let downloads = 0;
  const { runtime, targetPath } = await zipFixture(t, (request, response) => {
    if (request.url.endsWith('/zip-manifest')) {
      response.writeHead(200, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ code: 200, data: { id: '599', items: [
        { kind: 'ORIGINAL', source: 'COS', url: imageRoute, expiresAt: new Date(Date.now() + 60000).toISOString() },
      ] } }));
      return;
    }
    assert.equal(request.url, '/cos-fixture');
    response.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': image.length });
    response.write(image.subarray(0, 1));
    if (downloads === 1) return;
    let offset = 1;
    const chunks = setInterval(() => {
      response.write(image.subarray(offset, ++offset));
      if (offset === image.length) response.end();
    }, 70);
    response.once('close', () => clearInterval(chunks));
  });
  const fetchFile = globalThis.fetch;
  t.mock.method(globalThis, 'fetch', (url, options) => {
    if (url !== imageRoute) return fetchFile(url, options);
    assert.equal(options.headers, undefined);
    assert.equal(options.redirect, 'error');
    downloads += 1;
    return fetchFile(`${runtime.runtime.getConfig().base}/cos-fixture`, options);
  });
  const schedule = globalThis.setTimeout;
  t.mock.method(globalThis, 'setTimeout', (callback, delay, ...args) =>
    schedule(callback, delay === 45000 ? 350 : delay, ...args));

  const result = await runtime.downloadJobZip('599', targetPath);
  assert.deepEqual(result, { jobId: '599', count: 1, path: targetPath });
  assert.equal(downloads, 2);
  assert.deepEqual(fs.readFileSync(targetPath), buildStoreZip([{ name: '01-ORIGINAL.jpg', data: image }]));
});
