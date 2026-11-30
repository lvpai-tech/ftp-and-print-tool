'use strict';

const fs = require('node:fs');
const path = require('node:path');

/**
 * 本机单实例锁（文件锁 + PID）。同机第二个进程启动时失败退出。
 * 注：跨机抢队列仍靠服务端 claim；本锁只防同目录重复启动。
 */
function acquireLock(lockDir, options = {}) {
  const { appRoot } = require('./paths');
  const dir = lockDir || path.join(appRoot(), '.runtime');
  fs.mkdirSync(dir, { recursive: true });
  const lockPath = path.join(dir, 'print-desktop.lock');
  const payload = `${process.pid}\n${new Date().toISOString()}\n`;

  function tryCreate() {
    const fd = fs.openSync(lockPath, 'wx');
    fs.writeFileSync(fd, payload);
    fs.closeSync(fd);
  }

  try {
    tryCreate();
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    const guard = path.join(dir, 'print-desktop.takeover');
    const locked = () => Object.assign(new Error('已有打印服务在运行或正在启动'), { code: 'ELOCKED' });
    let fd;
    try {
      fd = fs.openSync(guard, 'wx');
    } catch (cause) {
      if (cause.code === 'EEXIST') throw locked();
      throw cause;
    }
    try {
      // Dart 也会在独占创建后写入 PID。空锁可能刚被取得，不能当作陈旧锁。
      if (fs.existsSync(lockPath)) {
        const existing = fs.readFileSync(lockPath, 'utf8');
        const pid = Number((existing.split(/\r?\n/)[0] || '').trim());
        if (!Number.isSafeInteger(pid) || pid <= 0 || (isPidAlive(pid) && !options.force)) throw locked();
        fs.unlinkSync(lockPath);
      }
      tryCreate();
    } finally {
      fs.closeSync(fd);
      fs.unlinkSync(guard);
    }
  }

  let released = false;
  const release = () => {
    if (released) return;
    released = true;
    try {
      const existing = fs.readFileSync(lockPath, 'utf8');
      const pid = Number((existing.split(/\r?\n/)[0] || '').trim());
      if (pid === process.pid) fs.unlinkSync(lockPath);
    } catch {
      /* ignore */
    }
  };

  process.on('exit', release);
  process.on('SIGINT', () => {
    release();
    process.exit(0);
  });
  process.on('SIGTERM', () => {
    release();
    process.exit(0);
  });

  return { lockPath, release };
}

function isPidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error && error.code === 'EPERM';
  }
}

module.exports = { acquireLock, isPidAlive };
