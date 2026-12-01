'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { claimJob, downloadFile, reportResult } = require('./api');
const { requirePrinter, resolvePrinter, runPrintCommand, summarizePrinters } = require('./print');
const { assertPrinterReady, watchAfterSubmit, cancelPendingLvpaiJobs } = require('./printer-status');
const { usesMacPrintScript } = require('./mac-printer');
const { matchesSheets } = require('./print-recovery');

const CHECK_PAPER_HINT =
  '请核对实物：剩余未出点「继续打印」；纸已齐点「确认已打印」；要整单重打先「标记未打印」';

/**
 * 将条目按 copies 展开为单张（每张 copies=1），保证缺纸时可精确记进度。
 * @param {Array<{kind:string,copies?:number,label?:string,fileUrl:string}>} items
 */
function expandSheets(items) {
  const sheets = [];
  for (const item of items || []) {
    if (!item) continue;
    const copies = Math.max(1, Number(item.copies) || 1);
    for (let i = 0; i < copies; i += 1) {
      sheets.push({
        kind: item.kind,
        copies: 1,
        label: item.label || item.kind,
        fileUrl: item.fileUrl,
      });
    }
  }
  return sheets;
}

/**
 * 处理已领取的 PHOTOS 任务（下载→逐张本机打印并观察→回写）。
 * 配置了 statusCommand 时：每张送打前检查、送打后观察完成才计入进度；缺纸等异常整单 FAILED 并带 completedSheets。
 * 未配置 statusCommand 时，全部命令退出码 0 即 PRINTED（无法分张确认）。
 * 回写网络失败会重试后抛错，调用方不得因此再次 claim 同一任务或本地重打。
 */
async function processClaimedJob(config, job, hooks = {}) {
  if (!job) return { state: 'IDLE' };

  if (typeof hooks.onClaimed === 'function') {
    hooks.onClaimed(job);
  }

  // 防御：claim 接口应只发 PHOTOS；若服务端误下发其它 target，整单 FAILED，不落盘、不出片。
  if (job.target != null && String(job.target).toUpperCase() !== 'PHOTOS') {
    const reason = `拒绝非PHOTOS任务：${job.target}`.slice(0, 480);
    await reportResult(config, job.id, { attempt: job.attempt, status: 'FAILED', printer: '', reason, completedSheets: 0 });
    return { state: 'FAILED', jobId: job.id, reason, printer: '', completedSheets: 0 };
  }

  const usedPrinters = [];
  const sheets = expandSheets(job.items || []);
  const totalSheets = sheets.length;
  const startAt = Math.max(0, Math.min(totalSheets, Number(job.completedSheets) || 0));
  const skipPrint = Boolean(hooks.skipPrint || config.skipPrint);
  const ignorePaperOut = Boolean(hooks.ignorePaperOut);
  const checkPrinter = !skipPrint && Array.isArray(config.statusCommand);
  const requireCupsJobId = checkPrinter && (usesMacPrintScript(config.command)
    || config.statusCommand.some((part) => part.includes('{jobId}')));
  const recovery = hooks.recovery;
  let record = hooks.record;
  if (record && !matchesSheets(record, sheets)) throw new Error('工单打印清单已变化，请联系运营核对');
  if (recovery && !record) record = recovery.begin(job, sheets, startAt, hooks.row, config.printer);
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), `print-job-${job.id}-`));
  let completedSheets = record ? record.sheets.filter(sheet => sheet.state === 'DONE').length : startAt;
  let printerSummary = '';
  const fileCache = new Map();
  const downloads = new AbortController();
  let prefetch;

  async function loadFile(item) {
    const cached = fileCache.get(item.fileUrl);
    if (cached) return cached;
    const { buffer, contentType } = await downloadFile(config, item.fileUrl, downloads.signal);
    const extension = contentType.includes('png') ? '.png' : '.jpg';
    const file = path.join(directory, `${fileCache.size}-${item.kind}${extension}`);
    await fs.promises.writeFile(file, buffer);
    fileCache.set(item.fileUrl, file);
    return file;
  }

  const sheetSettleMs =
    config.printerSheetSettleMs != null
      ? config.printerSheetSettleMs
      : Math.min(Number(config.printerSettleMs) || 30000, 10000);

  try {
    for (let index = record ? 0 : startAt; index < sheets.length; index += 1) {
      const item = sheets[index];
      if (record?.sheets[index].state === 'DONE') continue;
      const printer = resolvePrinter(config, item.kind, skipPrint);
      if (prefetch) {
        await prefetch;
        prefetch = undefined;
      }
      const file = await loadFile(item);
      let verified = skipPrint;
      if (skipPrint) {
        usedPrinters.push({ kind: item.kind, printer: `${printer || 'dry'}(skip-print)` });
      } else {
        if (checkPrinter) await assertPrinterReady(config, printer, { ignorePaperOut });
        const submittedAt = Date.now();
        if (record) record = recovery.beforeSubmit(record, index, printer, item.kind, config.location);
        const documentName = record?.sheets[index].documentName;
        const windowsScript = config.command.some(part => /(?:^|[\\/])print-image\.ps1$/i.test(part));
        const { cupsJobId, windowsJobId } = await runPrintCommand(config, item, file, printer, documentName)
          .catch((error) => {
            if (record && error.beforeSubmission) {
              record = recovery.mark(record, index, { state: 'READY', documentName: undefined });
            }
            throw error;
          });
        const spoolId = cupsJobId ?? windowsJobId;
        if (record && spoolId != null) record = recovery.mark(record, index, { spoolId });
        usedPrinters.push({ kind: item.kind, printer });
        if (checkPrinter) {
          try {
            if (requireCupsJobId && cupsJobId == null) throw new Error('系统已受理，但未返回可核对的 CUPS 作业编号');
            let nextIndex = index + 1;
            while (record?.sheets[nextIndex]?.state === 'DONE') nextIndex += 1;
            const next = sheets[nextIndex];
            if (next && !fileCache.has(next.fileUrl)) {
              // A failed prefetch leaves the normal download available when the next sheet is due.
              prefetch = loadFile(next).catch(() => {});
            }
            verified = await watchAfterSubmit(config, [printer], submittedAt, {
              ...hooks.watchOptions,
              settleMs: sheetSettleMs,
              ignorePaperOut,
              cupsJobId: requireCupsJobId ? cupsJobId : undefined,
              windowsJobId,
              documentName: windowsScript || windowsJobId != null ? documentName : undefined,
              onJobId(id) {
                if (record && windowsScript && record.sheets[index].spoolId !== id) {
                  record = recovery.mark(record, index, { spoolId: id });
                }
              },
            });
          } catch (error) {
            let cancellation = '';
            if (!requireCupsJobId || cupsJobId != null) {
              const { cancelled } = await cancelPendingLvpaiJobs(config, printer,
                requireCupsJobId ? cupsJobId : undefined, windowsScript || windowsJobId != null ? documentName : undefined,
                windowsJobId)
                .catch(() => ({ cancelled: 0 }));
              if (spoolId != null) {
                const source = cupsJobId != null ? 'CUPS 作业' : '系统作业';
                cancellation = `。${source} ${spoolId}${cancelled ? '已受理取消' : '未确认取消'}`;
              }
            }
            throw new Error(`${error.message}${cancellation}。${CHECK_PAPER_HINT}`);
          }
        }
      }
      // 队列消失或只有系统受理时，闪退恢复仍须核对纸面。
      if (record && verified) record = recovery.mark(record, index, { state: 'DONE' });
      completedSheets += 1;
      if (typeof hooks.onItemPrinted === 'function') {
        hooks.onItemPrinted({
          jobId: job.id,
          kind: item.kind,
          printer,
          skipPrint,
          sheetIndex: index,
          completedSheets,
          totalSheets,
        });
      }
    }
    printerSummary = summarizePrinters(record && !skipPrint
      ? record.sheets.filter(sheet => sheet.printer) : usedPrinters);
  } catch (error) {
    downloads.abort();
    const progress =
      totalSheets > 0 ? `（已完成${completedSheets}/${totalSheets}张，待继续）` : '';
    const reason = `${error.message}${progress}`.slice(0, 480);
    printerSummary = summarizePrinters(usedPrinters) || config.printer || '';
    const result = {
      attempt: job.attempt,
      status: 'FAILED',
      printer: printerSummary,
      reason,
      completedSheets,
    };
    if (record && (record.sheets.some((sheet, index) => sheet.state === 'UNCERTAIN'
        || (index >= completedSheets && sheet.state === 'DONE'))
        || (config.photoPrinters && /缺纸|卡纸|离线/.test(error.message)))) {
      throw new Error(`${error.message}。本机已保留逐张记录，请核对中断工单`);
    }
    if (record) record = recovery.seal(record, result);
    const written = await reportResult(config, job.id, result);
    if (record && written?.status !== result.status) throw new Error('服务端未确认打印结果');
    if (record) recovery.remove(record.id);
    return {
      state: 'FAILED',
      jobId: job.id,
      reason,
      printer: printerSummary,
      completedSheets,
      totalSheets,
    };
  } finally {
    downloads.abort();
    await prefetch;
    fs.rmSync(directory, { recursive: true, force: true });
  }

  const result = {
    attempt: job.attempt,
    status: 'PRINTED',
    printer: printerSummary,
    completedSheets: totalSheets,
  };
  if (record) record = recovery.seal(record, result);
  const written = await reportResult(config, job.id, result);
  if (record && written?.status !== result.status) throw new Error('服务端未确认打印结果');
  if (record) recovery.remove(record.id);
  return {
    state: 'PRINTED',
    jobId: job.id,
    printer: printerSummary,
    completedSheets: totalSheets,
    totalSheets,
  };
}

/**
 * 领取并处理一个 PHOTOS 任务。
 */
async function runOnce(config, hooks = {}) {
  if (!config.skipPrint && !hooks.skipPrint) requirePrinter(config);
  const job = await claimJob(config);
  if (!job) return { state: 'IDLE' };
  return processClaimedJob(config, job, hooks);
}

module.exports = { runOnce, processClaimedJob, expandSheets };
