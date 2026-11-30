'use strict';

const { spawn } = require('node:child_process');
const path = require('node:path');
const { appRoot } = require('./paths');
const { cancelMacJob } = require('./mac-printer');
const { windowsPrintHelper, callWindowsPrinter, usesWindowsPrintHelper } = require('./windows-printer');

/**
 * 打印机就绪检查与送打后观察。
 * 打印命令退出码0表示系统队列已受理，缺纸、卡纸等由驱动稍后上报；
 * 这里读取驱动状态拦截已知异常，但仍不能证明纸张真正出纸。
 */

/** 驱动上报的打印机异常，出现即不可送打或判为送打后异常。 */
const PRINTER_FAULTS = {
  PaperOut: '缺纸',
  PaperJam: '卡纸',
  PaperProblem: '纸张异常',
  ManualFeed: '等待手动进纸',
  Offline: '离线',
  Error: '故障',
  Paused: '已暂停',
  DoorOpen: '盖板打开',
  NoToner: '缺墨',
  OutputBinFull: '出纸托盘已满',
  NotAvailable: '不可用',
  UserIntervention: '需要人工处理',
  OutOfMemory: '内存不足',
  ServerUnknown: '状态未知',
};

/** 打印机仍在处理中的状态：送打后需等其结束再判定。 */
const PRINTER_BUSY = new Set(['Printing', 'Busy', 'Processing', 'IOActive', 'WarmingUp', 'Initializing', 'Waiting']);

/** 队列中单个打印作业的异常状态。 */
const JOB_FAULTS = {
  Error: '出错',
  Offline: '打印机离线',
  PaperOut: '缺纸',
  Blocked: '被阻塞',
  UserIntervention: '需要人工处理',
  Paused: '已暂停',
  Deleting: '已被取消',
  Deleted: '已被取消',
};
const CUPS_JOB_FAULTS = { ...PRINTER_FAULTS, ...JOB_FAULTS, Unconfirmed: '已转交设备，无法确认出纸' };

/** 队列中单个打印作业的已结束状态。 */
const JOB_DONE = new Set(['Complete', 'Completed', 'Printed']);
const JOB_IN_PROGRESS = new Set(['Spooling', 'Printing', 'Paused', 'Deleting']);
let nextReading = 0;

function splitFlags(value) {
  return String(value || '')
    .split(',')
    .map((part) => part.trim())
    .filter(Boolean);
}

function describe(flags, table) {
  return flags.filter(flag => Object.hasOwn(table, flag)).map(flag => table[flag]);
}

function buildStatusArgs(config, printer, jobId) {
  const scriptDir = config.scriptDir || path.join(appRoot(), 'scripts');
  const values = { printer, scriptDir, node: process.execPath, winPrint: windowsPrintHelper(), jobId: String(jobId ?? '') };
  return config.statusCommand.map((part) =>
    part.replace(/\{(printer|scriptDir|node|winPrint|jobId)\}/g, (_, key) => values[key]),
  );
}

/**
 * 运行 statusCommand 读取打印机状态。命令失败或输出不是约定JSON时抛错，调用方按未就绪处理。
 * @returns {Promise<{printer:string, printerStatus:string, jobs:Array<{id:number, documentName:string, status:string, submittedAt?:string}>}>}
 */
async function probePrinter(config, printer, jobId) {
  const startedAt = performance.now();
  const readingId = ++nextReading;
  const observe = snapshot => {
    try {
      config.observePrinter?.(printer, snapshot, readingId, Math.round(performance.now() - startedAt));
    } catch {
      // 状态展示和诊断失败时，领单和送打仍按系统队列读数判断。
    }
  };
  let snapshot;
  try {
    snapshot = await readPrinter(config, printer, jobId);
  } catch (error) {
    observe(null);
    throw error;
  }
  observe(snapshot);
  return snapshot;
}

function readPrinter(config, printer, jobId) {
  const args = buildStatusArgs(config, printer, jobId);
  return new Promise((resolve, reject) => {
    const child = spawn(args[0], args.slice(1), {
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
      signal: AbortSignal.timeout(15000),
    });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8').on('data', (chunk) => {
      stdout += chunk;
    });
    child.stderr.on('data', (chunk) => {
      stderr = (stderr + chunk).slice(-300);
    });
    child.on('error', (error) => {
      reject(new Error(`无法读取打印机状态：${error.message}`));
    });
    child.on('close', (code) => {
      if (code !== 0) {
        reject(new Error(`无法读取打印机状态（退出码${code}）：${stderr.trim()}`));
        return;
      }
      let parsed;
      try {
        parsed = JSON.parse(stdout.trim());
      } catch (error) {
        reject(new Error(`打印机状态输出不是JSON：${stdout.trim().slice(0, 120)}`));
        return;
      }
      if (!parsed || typeof parsed.printerStatus !== 'string' || !Array.isArray(parsed.jobs)) {
        reject(new Error('打印机状态输出缺少 printerStatus 或 jobs'));
        return;
      }
      resolve(parsed);
    });
  });
}

/** 打印机自身的异常说明；无异常返回空数组。 */
function printerFaults(snapshot) {
  return describe(splitFlags(snapshot.printerStatus), PRINTER_FAULTS);
}

function printerQueueBusy(snapshot) {
  return splitFlags(snapshot.printerStatus).some(flag => PRINTER_BUSY.has(flag))
    || snapshot.jobs.some(job => {
      const flags = splitFlags(job.status);
      return flags.some(flag => JOB_IN_PROGRESS.has(flag))
        || !flags.some(flag => JOB_DONE.has(flag) || ['Deleted', 'Transferred'].includes(flag));
    });
}

function describePrinter(snapshot) {
  if (!snapshot) {
    return { status: 'unavailable', reasonCode: 'ReadFailed', reason: '无法读取系统队列状态' };
  }
  const flags = splitFlags(snapshot.printerStatus);
  const faults = printerFaults(snapshot);
  if (faults.length) {
    const offline = flags.includes('Offline');
    return {
      status: offline ? 'offline' : 'fault',
      reasonCode: offline ? 'Offline' : flags.find(flag => Object.hasOwn(PRINTER_FAULTS, flag)),
      reason: faults.join('、'),
    };
  }
  if (printerQueueBusy(snapshot)) {
    return { status: 'busy', reasonCode: 'QueueBusy', reason: '系统队列忙碌或正在准备' };
  }
  if (flags.some(flag => flag === 'Normal' || flag === 'Idle' || flag === 'Ready')) {
    return { status: 'ready', reasonCode: null, reason: '' };
  }
  return { status: 'unavailable', reasonCode: 'UnknownState', reason: '系统队列未报告可识别的状态' };
}

function reportedPrinterFlags(snapshot) {
  return splitFlags(snapshot?.printerStatus).filter(flag =>
    Object.hasOwn(PRINTER_FAULTS, flag) || PRINTER_BUSY.has(flag)
      || flag === 'Normal' || flag === 'Idle' || flag === 'Ready').join(', ');
}

/**
 * @param {string[]} faults
 * @param {{ignorePaperOut?:boolean}} [options]
 */
function filterPrinterFaults(faults, options = {}) {
  const list = Array.isArray(faults) ? faults.slice() : [];
  if (options.ignorePaperOut) {
    // 打印机 PaperOut →「缺纸」；作业 PaperOut →「作业缺纸」
    return list.filter((fault) => fault !== '缺纸' && fault !== '作业缺纸');
  }
  return list;
}

/** 是否仅为缺纸（可提示用户确认后试打印 / 正式打印）。 */
function isOnlyPaperOut(faults) {
  return Array.isArray(faults) && faults.length > 0 && faults.every((fault) => fault === '缺纸');
}

/**
 * 送打前检查：打印机有已知异常或状态读不到时抛错，不送打。
 * @param {{ignorePaperOut?: boolean}} [options] 用户确认缺纸误报后可忽略缺纸
 */
async function assertPrinterReady(config, printer, options = {}) {
  const snapshot = await probePrinter(config, printer);
  const faults = filterPrinterFaults(printerFaults(snapshot), options);
  if (faults.length) {
    throw new Error(`打印机未就绪：${printer}（${faults.join('、')}）`);
  }
  return snapshot;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * 送打后观察：本单作业在队列里结束、打印机不再忙且连续 printerSettleMs 无异常才算完成。
 * 期间出现缺纸等异常或超过 printerWatchMaxMs 抛错；此时纸可能已出或会在补纸后续打，须人工核对实物。
 * @param {string[]} printers 本单用过的打印机
 * @param {number} sinceMs 本单开始送打的时间戳，用于从队列中挑出本单作业
 */
async function watchAfterSubmit(config, printers, sinceMs, options = {}) {
  const now = options.now || (() => Date.now());
  const wait = options.sleep || sleep;
  const settleMs = options.settleMs != null ? options.settleMs : config.printerSettleMs;
  const maxMs = config.printerWatchMaxMs;
  const pollMs = config.printerPollMs;
  const ignorePaperOut = Boolean(options.ignorePaperOut);
  const exactJobId = options.cupsJobId ?? options.windowsJobId;
  const jobFaults = options.cupsJobId != null ? CUPS_JOB_FAULTS : JOB_FAULTS;
  const startedAt = now();
  const settledSince = new Map();
  const pending = new Set(printers);
  const verified = new Set();

  while (pending.size) {
    for (const printer of [...pending]) {
      const snapshot = await probePrinter(config, printer, options.cupsJobId);
      const faults = printerFaults(snapshot);
      if (options.windowsJobId != null && options.documentName && snapshot.jobs.some(
        (job) => job.id === options.windowsJobId && job.documentName !== options.documentName,
      )) {
        throw new Error(`系统作业 ${options.windowsJobId} 的文档名称不匹配：${printer}`);
      }
      const ours = exactJobId != null
        ? snapshot.jobs.filter((job) => job.id === exactJobId
          && (!options.documentName || job.documentName === options.documentName))
        : snapshot.jobs.filter((job) =>
          options.documentName ? job.documentName === options.documentName
            : String(job.documentName || '').startsWith('lvpai-') && Date.parse(job.submittedAt) >= sinceMs - 5000);
      if (exactJobId == null && ours.length === 1 && Number.isInteger(ours[0].id)) options.onJobId?.(ours[0].id);
      for (const job of ours) {
        faults.push(...describe(splitFlags(job.status), jobFaults).map((text) => `作业${text}`));
      }
      const blocking = filterPrinterFaults(faults, { ignorePaperOut });
      if (blocking.length) {
        throw new Error(`已送打印机后出现异常：${printer}（${[...new Set(blocking)].join('、')}）`);
      }
      const jobsDone = (options.cupsJobId == null || ours.length === 1) && ours.every((job) => {
        const flags = splitFlags(job.status);
        if (options.windowsJobId != null && flags.some((flag) => JOB_IN_PROGRESS.has(flag))) return false;
        return flags.some((flag) => JOB_DONE.has(flag) || (options.windowsJobId != null && flag === 'Transferred'));
      });
      const busy = splitFlags(snapshot.printerStatus).some((flag) => PRINTER_BUSY.has(flag));
      if (jobsDone && ours.length === 1 && (exactJobId != null || options.documentName)
          && !splitFlags(ours[0].status).includes('Transferred')
          && splitFlags(ours[0].status).some((flag) => JOB_DONE.has(flag))) verified.add(printer);
      if (!jobsDone || busy) {
        settledSince.delete(printer);
      } else if (!settledSince.has(printer)) {
        settledSince.set(printer, now());
      }
      if (settledSince.has(printer) && now() - settledSince.get(printer) >= settleMs) {
        pending.delete(printer);
      }
    }
    if (!pending.size) return printers.every(printer => verified.has(printer));
    if (now() - startedAt >= maxMs) {
      const jobLabel = exactJobId == null ? '' : `，${options.cupsJobId == null ? '系统' : 'CUPS'} 作业 ${exactJobId}`;
      throw new Error(`等待打印机完成超时（${Math.round(maxMs / 1000)}秒${jobLabel}）：${[...pending].join('、')}`);
    }
    await wait(pollMs);
  }
}

function recoveryQueueState(snapshot, documentName, jobId) {
  const matches = snapshot.jobs.filter(job => job.documentName === documentName
    && (jobId == null || job.id === jobId));
  if (matches.length !== 1) return matches.length ? 'ACTIVE' : 'UNAVAILABLE';
  const flags = splitFlags(matches[0].status);
  if (flags.includes('Deleted') || flags.includes('Unconfirmed')) return 'UNAVAILABLE';
  if (flags.includes('Transferred')) {
    return flags.some(flag => JOB_IN_PROGRESS.has(flag)) ? 'ACTIVE' : 'UNAVAILABLE';
  }
  if (flags.some(flag => JOB_DONE.has(flag))) {
    const blocked = printerFaults(snapshot).length || describe(flags, CUPS_JOB_FAULTS).length
      || splitFlags(snapshot.printerStatus).some(flag => PRINTER_BUSY.has(flag));
    return blocked ? 'UNAVAILABLE' : 'DONE';
  }
  return 'ACTIVE';
}

/**
 * CUPS 按作业 ID 取消，Win32 同时核对作业 ID 和文档名。
 * 取消失败不覆盖送打后的原始异常。
 */
async function cancelPendingLvpaiJobs(config, printer, cupsJobId, documentName, windowsJobId) {
  if (!printer || !Array.isArray(config.statusCommand)) return { cancelled: 0 };
  if (cupsJobId != null) {
    const cancelled = await cancelMacJob(printer, cupsJobId).catch(() => false);
    return { cancelled: cancelled ? 1 : 0 };
  }
  if (usesWindowsPrintHelper(config.command || [])) {
    if (!Number.isInteger(windowsJobId) || !documentName) return { cancelled: 0 };
    return callWindowsPrinter(['cancel', printer, String(windowsJobId), documentName]);
  }
  const platform = config.platform || process.platform;
  if (platform !== 'win32') return { cancelled: 0 };
  const safe = String(printer).replace(/'/g, "''");
  const match = documentName
    ? `-eq '${documentName.replace(/'/g, "''")}'`
    : "-like 'lvpai-*'";
  const script = [
    `$ErrorActionPreference='SilentlyContinue'`,
    `$jobs = @(Get-PrintJob -PrinterName '${safe}' | Where-Object {`,
    `  $_.DocumentName ${match} -and`,
    `  ($_.JobStatus -notmatch 'Completed|Printed|Deleted|Deleting')`,
    `})`,
    `$n = 0`,
    `foreach ($j in $jobs) { try { Remove-PrintJob -InputObject $j; $n++ } catch {} }`,
    `Write-Output $n`,
  ].join('; ');
  return new Promise((resolve) => {
    const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', script], {
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    child.stdout.on('data', (chunk) => {
      stdout += chunk;
    });
    child.on('error', () => resolve({ cancelled: 0 }));
    child.on('close', () => {
      const n = Number(String(stdout).trim());
      resolve({ cancelled: Number.isFinite(n) ? n : 0 });
    });
  });
}

module.exports = {
  PRINTER_FAULTS,
  probePrinter,
  describePrinter,
  reportedPrinterFlags,
  printerFaults,
  printerQueueBusy,
  filterPrinterFaults,
  isOnlyPaperOut,
  assertPrinterReady,
  watchAfterSubmit,
  recoveryQueueState,
  cancelPendingLvpaiJobs,
};
