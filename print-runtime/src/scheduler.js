'use strict';

const { listJobs, listGenerating, claimJob, beginJob, beginSelectedJob, continueJob, recoverJob, previewJob, reportResult,
  requeueJobs, confirmPrintedJobs } = require('./api');
const { processClaimedJob, expandSheets } = require('./agent');
const { createPrintRecovery, matchesSheets, readRecoveryQueue } = require('./print-recovery');
const { requirePrinter, summarizePrinters } = require('./print');
const {
  assertPrinterReady,
  describePrinter,
  probePrinter,
  printerFaults,
  printerQueueBusy,
  filterPrinterFaults,
  isOnlyPaperOut,
} = require('./printer-status');

/**
 * 在线任务列表 + 手动/自动打印。本机不囤单；无接单暂停概念。
 * 自动打印开时按 autoPrintMs（默认 5 分钟）拉 UNPRINTED 并依次打印。
 */
function createScheduler(options = {}) {
  let config = options.config;
  let stopBatchGeneration = 0;
  let autoPrint = options.autoPrint !== undefined ? Boolean(options.autoPrint) : false;
  let running = false;
  let printBusy = false;
  let listBusy = false;
  let listRequest = 0;
  let listError = '';
  let autoTimer = null;
  let listTimer = null;
  let currentJob = null;
  const parallelJobs = new Map();
  const printerErrors = new Map();
  const idleAutoWakeups = new Set();
  let autoCycle = null;
  let resumeAutoPrinter;
  let autoWakePending = false;
  const isPrinting = () => printBusy || parallelJobs.size > 0;
  let lastError = '';
  let phase = 'stopped';
  let jobQuery = {
    printStatus: 'UNPRINTED',
    createdFrom: '',
    createdTo: '',
    pageNum: 1,
    pageSize: 20,
  };
  let jobPage = { list: [], total: 0, pageNum: 1, pageSize: 20 };
  let printIssues = null;
  let printIssuesError = '';
  const localPrintIssues = new Map();
  const usesRecovery = options.includePrintIssues && config?.lockDir;
  let recovery = usesRecovery ? createPrintRecovery(config) : null;
  let recoverySync = null;
  let recoveryError = '';

  const history = options.history;
  const onStateChange = typeof options.onStateChange === 'function' ? options.onStateChange : () => {};
  const notify = typeof options.notify === 'function' ? options.notify : () => {};
  const log = typeof options.log === 'function' ? options.log : (msg) => console.log(msg);

  function emit() {
    onStateChange(getState());
  }

  function matchesQueueDates(row) {
    if (jobQuery.printStatus !== 'UNPRINTED') return false;
    const { createdFrom, createdTo } = jobQuery;
    if (!createdFrom && !createdTo) return true;
    const createdAt = Date.parse(row.createdAt);
    return Number.isFinite(createdAt)
      && (!createdFrom || createdAt >= Date.parse(createdFrom))
      && (!createdTo || createdAt <= Date.parse(createdTo));
  }

  function getState() {
    const activeJobs = [currentJob, ...parallelJobs.values()].filter(job => job?.id);
    const activeIds = new Set(activeJobs.map(job => String(job.id)));
    const activeRows = activeJobs.flatMap(job => job.row && matchesQueueDates(job.row) ? [job.row] : []);
    return {
      running,
      autoPrint,
      printBusy: isPrinting(),
      manualPrintBusy: printBusy,
      listBusy,
      listError,
      printIssues,
      printIssuesError,
      busy: isPrinting() || listBusy,
      phase,
      jobQuery: { ...jobQuery },
      jobPage: {
        list: jobPage.list || [],
        total: jobPage.total || 0,
        pageNum: jobPage.pageNum || 1,
        pageSize: jobPage.pageSize || 20,
      },
      currentJob: activeJobs.length
        ? { id: activeJobs[0].id, itemCount: (activeJobs[0].items || []).length }
        : null,
      activePrintJob: activeRows[0] || null,
      activePrintJobs: activeRows,
      occupiedPrinters: [...parallelJobs.keys(), ...(currentJob?.printer ? [currentJob.printer] : [])],
      printerErrors: Object.fromEntries(printerErrors),
      localPrintIssues: [...localPrintIssues.values()].filter(matchesQueueDates),
      recoveryJobs: [...(recovery?.jobs.values() || [])]
        .filter(record => !activeIds.has(record.id)).map(recoveryRow),
      recoveryError: recovery?.error || recoveryError,
      lastError: lastError || '',
      autoPrintMs: config.autoPrintMs,
      listRefreshMs: config.listRefreshMs,
    };
  }

  function setConfig(next) {
    autoWakePending = false;
    if (next.base !== config.base || next.token !== config.token
        || next.activeScenicProfileId !== config.activeScenicProfileId) {
      listRequest += 1;
      listBusy = false;
      jobQuery = { ...jobQuery, pageNum: 1, ...(options.includePrintIssues ? { issuePage: 1 } : {}) };
      clearJobPage();
      localPrintIssues.clear();
      recovery = usesRecovery ? createPrintRecovery(next) : null;
      recoveryError = '';
    }
    if (next.photoPrinters !== config.photoPrinters) printerErrors.clear();
    config = next;
    if (next && next.autoPrint !== undefined) {
      autoPrint = Boolean(next.autoPrint);
    }
    if (history && typeof history.setLimit === 'function') {
      history.setLimit(next.historyLimit);
    }
    emit();
    if (running) {
      scheduleAuto();
      scheduleListRefresh();
    }
  }

  function setAutoPrint(enabled) {
    if (enabled && !config.skipPrint) {
      if (config.photoPrinters && !config.photoPrinters.some(device => device.autoPrint)) {
        throw new Error('请先在打印设置启用至少一台自动派单的照片打印机');
      }
      requirePrinter(config);
    }
    if (!enabled) {
      stopBatchGeneration += 1;
      autoWakePending = false;
      for (const wake of idleAutoWakeups) wake();
    }
    autoPrint = Boolean(enabled);
    log(`[${new Date().toISOString()}] 自动打印已${autoPrint ? '开启' : '关闭'}`);
    emit();
    scheduleAuto();
    if (autoPrint && !isPrinting()) {
      Promise.resolve().then(runAutoPrintCycle).catch((error) => {
        lastError = String(error.message || error).slice(0, 480);
        emit();
      });
    }
    return autoPrint;
  }

  function setJobQuery(patch = {}) {
    const next = { ...jobQuery, ...patch };
    next.printStatus = String(next.printStatus || 'ALL').toUpperCase();
    if (!['ALL', 'PRINTED', 'UNPRINTED', 'FAILED', 'GENERATING'].includes(next.printStatus)) {
      throw new Error('状态仅支持全部/已打印/未打印/打印失败/生成中');
    }
    next.pageNum = Math.max(1, Number(next.pageNum) || 1);
    next.pageSize = Math.min(100, Math.max(1, Number(next.pageSize) || 20));
    if (options.includePrintIssues) next.issuePage = Math.max(1, Number(next.issuePage) || 1);
    next.createdFrom = next.createdFrom ? String(next.createdFrom) : '';
    next.createdTo = next.createdTo ? String(next.createdTo) : '';
    const changed = Object.keys(next).some((key) => next[key] !== jobQuery[key]);
    jobQuery = next;
    if (changed) clearJobPage();
    return refreshJobs();
  }

  function clearJobPage() {
    jobPage = { list: [], total: 0, pageNum: jobQuery.pageNum, pageSize: jobQuery.pageSize };
    listError = '';
    printIssues = null;
    printIssuesError = '';
  }

  async function refreshPrintIssues(request, query) {
    if (!options.includePrintIssues || query.printStatus !== 'UNPRINTED') return;
    const pageSize = 10;
    const params = { ...query, printStatus: 'EXCEPTIONS', pageSize, pageNum: query.issuePage || 1 };
    try {
      const signal = AbortSignal.timeout(10000);
      const valid = (data) => Array.isArray(data?.list) && Number.isInteger(data.total)
        && Number.isInteger(data.pageNum) && Number.isInteger(data.pageSize);
      let data = await listJobs(config, params, signal);
      if (request !== listRequest) return;
      if (!valid(data)) throw new Error('打印异常列表响应不完整');
      const lastPage = Math.max(1, Math.ceil(data.total / pageSize));
      if (params.pageNum > lastPage) {
        data = await listJobs(config, { ...params, pageNum: lastPage }, signal);
        if (request !== listRequest) return;
        jobQuery.issuePage = lastPage;
      }
      if (!valid(data)) {
        throw new Error('打印异常列表响应不完整');
      }
      printIssues = data;
      printIssuesError = '';
      for (const row of data.list) localPrintIssues.delete(String(row.id));
    } catch (error) {
      if (request !== listRequest) return;
      printIssuesError = String(error.message || error).slice(0, 480);
    }
    emit();
  }

  async function refreshJobs() {
    if (!config || !config.token) {
      throw new Error('未配置打印密钥，无法查询任务');
    }
    const request = ++listRequest;
    const query = jobQuery;
    const generating = query.printStatus === 'GENERATING';
    listBusy = true;
    phase = printBusy ? 'printing' : 'listing';
    emit();
    const issues = refreshPrintIssues(request, query);
    try {
      const data = await (generating ? listGenerating : listJobs)(config, query);
      if (request !== listRequest) return jobPage;
      jobPage = {
        list: (Array.isArray(data?.list) ? data.list : []).map(row => {
          const pickupLocations = row.status === 'PRINTED' ? recovery?.locations(row.id, row.attempt) : null;
          return pickupLocations?.length ? { ...row, pickupLocations } : row;
        }),
        total: Number(data && data.total) || 0,
        pageNum: Number(data && data.pageNum) || query.pageNum,
        pageSize: Number(data && data.pageSize) || query.pageSize,
      };
      if (!generating) {
        for (const row of jobPage.list) localPrintIssues.delete(String(row.id));
      }
      listError = '';
      lastError = '';
      phase = printBusy ? 'printing' : 'idle';
      emit();
      return jobPage;
    } catch (error) {
      if (request !== listRequest) return jobPage;
      if (generating) clearJobPage();
      listError = String(error.message || error).slice(0, 480);
      lastError = listError;
      phase = 'error';
      log(`[${new Date().toISOString()}] 任务列表失败：${lastError}`);
      emit();
      throw error;
    } finally {
      await issues;
      await refreshRecovery();
      if (request === listRequest) {
        listBusy = false;
        if (phase === 'listing') phase = printBusy ? 'printing' : 'idle';
        emit();
      }
    }
  }

  function recoveryRow(record) {
    return { id: record.id, cardTail: record.cardTail, createdAt: record.createdAt,
      status: 'RECOVERY_REQUIRED', totalSheets: record.sheets.length,
      completedSheets: record.sheets.filter(sheet => sheet.state === 'DONE').length,
      printer: record.sheets.findLast(sheet => sheet.printer)?.printer || record.assignedPrinter,
      contentSummary: '本机打印中断', errorReason: record.result ? '结果待回写' : '请核对打印队列和纸面' };
  }

  async function reconcileRecord(store, credentials, record) {
    const job = await previewJob(credentials, record.id, AbortSignal.timeout(10000));
    if (!Number.isSafeInteger(job?.attempt)
        || !['QUEUED', 'CLAIMED', 'UNKNOWN', 'FAILED', 'PRINTED'].includes(job.status)) {
      throw new Error('服务端未返回工单恢复状态');
    }
    if (job.attempt !== record.attempt || ['QUEUED', 'FAILED', 'PRINTED'].includes(job.status)) {
      store.remove(record.id);
      return null;
    }
    if (!matchesSheets(record, expandSheets(job.items))) throw new Error('工单打印清单已变化，请联系运营核对');
    let active = false;
    for (const [index, sheet] of record.sheets.entries()) {
      if (sheet.state !== 'UNCERTAIN') continue;
      const state = await readRecoveryQueue(credentials, sheet);
      if (state === 'ACTIVE') active = true;
      if (state === 'DONE') record = store.mark(record, index, { state: 'DONE' });
    }
    if (!record.result && record.sheets.every(sheet => sheet.state === 'DONE')) {
      record = store.seal(record, { attempt: record.attempt, status: 'PRINTED',
        completedSheets: record.sheets.length,
        printer: summarizePrinters(record.sheets.filter(sheet => sheet.printer)) });
    }
    if (record.result) {
      const updated = await reportResult(credentials, record.id, record.result, { retries: 1 });
      if (updated?.status !== record.result.status) throw new Error('服务端未确认已回写打印结果');
      store.remove(record.id);
      clearPrintRow(record.id);
      return null;
    }
    return { record, active };
  }

  async function refreshRecovery() {
    if (!recovery || recovery.error || !config.token || isPrinting() || options.canTakeWork?.() === false) return;
    if (recoverySync) return recoverySync;
    const store = recovery;
    const credentials = config;
    recoverySync = (async () => {
      let error = '';
      for (const record of store.jobs.values()) {
        if (store !== recovery || options.canTakeWork?.() === false) break;
        try {
          await reconcileRecord(store, credentials, record);
        } catch (cause) {
          error = `工单 #${record.id} 恢复查询失败：${cause.message}`.slice(0, 320);
        }
      }
      if (store === recovery) recoveryError = error;
    })();
    try { await recoverySync; } finally { recoverySync = null; }
    if (store === recovery) emit();
  }

  function recoveryDetails(id) {
    const record = recovery?.jobs.get(String(id));
    if (!record) throw new Error('工单恢复记录已处理，请刷新列表');
    const originalPrinter = record.assignedPrinter || record.sheets.findLast(sheet => sheet.printer)?.printer;
    return { ...recoveryRow(record), resultPending: Boolean(record.result), originalPrinter,
      printers: config.photoPrinters?.map(device => ({ ...device, busy: parallelJobs.has(device.printer) })),
      sheets: record.sheets.map(({ kind, label, state, fileUrl, printer, location, spoolId }, index) => ({
        index, kind, label, state, printer, location, spoolId, fileUrl: fileUrl.replace('/files/', '/preview-files/'),
      })) };
  }

  function hasUncertainOnPrinter(store, printer, exceptId) {
    return [...(store?.jobs.values() || [])].some(record => record.id !== exceptId
      && !record.result && record.sheets.some(sheet => sheet.printer === printer && sheet.state === 'UNCERTAIN'));
  }

  async function recoverPrintJob(id, indexes, printer) {
    if (printBusy || recoverySync) throw new Error('正在处理打印任务，请稍候');
    id = String(id);
    const store = recovery;
    const record = store?.jobs.get(id);
    if (!record || store.error) throw new Error(store?.error || '工单恢复记录已处理，请刷新列表');
    if (!Array.isArray(indexes) || indexes.some(index => !Number.isSafeInteger(index)
        || index < 0 || index >= record.sheets.length)) throw new Error('补印照片选择无效');
    const selection = new Set(indexes);
    const originalPrinter = record.assignedPrinter || record.sheets.findLast(sheet => sheet.printer)?.printer;
    const target = printer || originalPrinter || config.printer;
    const device = config.photoPrinters?.find(entry => entry.printer === target);
    if (selection.size && config.photoPrinters && !device) throw new Error('请选择已配置的续打打印机');
    if (selection.size && parallelJobs.has(target)) throw new Error('该打印机正在打印，请选择空闲设备');
    const targetConfig = device ? { ...config, ...device } : { ...config, printer: target };
    if (selection.size && hasUncertainOnPrinter(store, target, id)) {
      throw new Error('这台打印机有另一份待核对工单，请先核对或选择其他设备');
    }
    printBusy = true;
    phase = 'printing';
    emit();
    try {
      const state = await reconcileRecord(store, config, record);
      if (!state) return;
      if (state.active) throw new Error('有照片仍在系统打印队列，请等出纸或确认已取消后再核对');
      const invalid = state.record.sheets.some((sheet, index) =>
        (sheet.state === 'READY' && !selection.has(index)) || (sheet.state === 'DONE' && selection.has(index)));
      if (invalid) throw new Error('已核对进度有变化，请重新打开工单确认照片');
      if (selection.size) await assertSelectedPrinterReady({}, targetConfig);
      const job = await recoverJob(config, id, record.attempt);
      if (String(job?.id) !== id || job.attempt !== record.attempt || job.status !== 'CLAIMED'
          || !matchesSheets(state.record, expandSheets(job.items))) throw new Error('工单恢复响应与本机记录不符');
      const checked = store.save({ ...state.record, ...(selection.size ? { assignedPrinter: target } : {}),
        sheets: state.record.sheets.map((sheet, index) => ({
        ...sheet, state: selection.has(index) ? 'READY' : 'DONE',
      })) });
      currentJob = { id: job.id, printer: target, items: job.items,
        row: printingRow(recoveryRow(checked), job, device) };
      emit();
      const result = await processClaimedJob(targetConfig, job, { recovery: store, record: checked,
        onItemPrinted: progress => updateCurrentProgress(progress) });
      await finishPrintResult(result);
    } finally {
      currentJob = null;
      printBusy = false;
      phase = 'idle';
      emit();
      if (running) await refreshJobs().catch(() => {});
    }
  }

  function assertNoRecovery(ids) {
    if (recovery?.error) throw new Error(recovery.error);
    if (ids.some(id => recovery?.jobs.has(id))) throw new Error('请先核对该工单的本机打印中断记录');
  }

  function updateCurrentProgress({ completedSheets, totalSheets }) {
    if (!currentJob?.row) return;
    currentJob.row = { ...currentJob.row, completedSheets, totalSheets };
    emit();
  }

  async function finishPrintResult(result, active = currentJob) {
    if (active?.row) {
      clearPrintRow(result.jobId);
      if (result.state === 'FAILED') {
        localPrintIssues.set(String(result.jobId), {
          ...active.row,
          status: 'FAILED',
          completedSheets: result.completedSheets,
          totalSheets: result.totalSheets ?? active.row.totalSheets,
          errorReason: result.reason,
        });
      }
    }
    if (active === currentJob) currentJob = null;
    lastError = result.state === 'FAILED' || result.state === 'ERROR' ? result.reason || result.state : '';
    if (history) {
      history.push({
        jobId: result.jobId,
        state: result.state,
        printer: result.printer || '',
        reason: result.reason || '',
      });
    }
    log(
      `[${new Date().toISOString()}] 任务${result.jobId} ${result.state}${
        result.reason ? ` ${result.reason}` : ''
      }`,
    );
    notify(result);
    emit();
  }

  function clearPrintRow(jobId) {
    const id = String(jobId);
    localPrintIssues.delete(id);
    // 结果变化后，废弃此前发出的待打印查询及其旧行。
    if (jobQuery.printStatus === 'UNPRINTED') {
      listRequest += 1;
      listBusy = false;
      const list = jobPage.list.filter((row) => String(row.id) !== id);
      jobPage = { ...jobPage, list, total: jobPage.total - (jobPage.list.length - list.length) };
    }
    if (printIssues) {
      const list = printIssues.list.filter((row) => String(row.id) !== id);
      printIssues = { ...printIssues, list, total: printIssues.total - (printIssues.list.length - list.length) };
    }
  }

  /**
   * 领单前检查选定的打印机。
   * - 默认：缺纸等异常直接抛错（自动打印仍硬拦）。
   * - paperOutConfirm：仅缺纸时返回 needConfirm，不领单，由界面确认后带 ignorePaperOut 再调。
   * - ignorePaperOut：本批忽略缺纸（含送打后观察），其它故障仍硬拦。
   */
  async function assertSelectedPrinterReady({ ignorePaperOut, paperOutConfirm, requireIdle } = {}, printConfig = config) {
    if (printConfig.skipPrint) return null;
    try {
      const printer = requirePrinter(printConfig);
      if (!Array.isArray(printConfig.statusCommand)) return null;
      if (ignorePaperOut) {
        await assertPrinterReady(printConfig, printer, { ignorePaperOut: true });
        return null;
      }
      const snapshot = await probePrinter(printConfig, printer);
      if (requireIdle) assertIdleQueue(snapshot);
      const faults = printerFaults(snapshot);
      if (paperOutConfirm && isOnlyPaperOut(faults)) {
        return {
          needConfirm: true,
          reason: '缺纸',
          printers: [printer],
          message: `打印机 ${printer} 驱动报告缺纸；若纸匣有纸，可能是误报。`
            + '确认后本批将忽略缺纸继续打印，请核对实物。',
        };
      }
      const blocking = filterPrinterFaults(faults, {});
      if (blocking.length) {
        throw new Error(`打印机未就绪：${printer}（${blocking.join('、')}）`);
      }
      return null;
    } catch (error) {
      lastError = `${error.message}，任务未领取，处理后再打印`.slice(0, 480);
      log(`[${new Date().toISOString()}] ${lastError}`);
      throw new Error(lastError);
    }
  }

  function assertIdleQueue(snapshot) {
    const state = describePrinter(snapshot);
    if (state.status !== 'ready') throw new Error(state.reason || '打印机未就绪');
  }

  async function runPrintPipeline(ids, mode, printOptions = {}, queueRows = jobPage.list) {
    const generation = stopBatchGeneration;
    const canTakeWork = () => (options.canTakeWork?.() ?? true) && generation === stopBatchGeneration;
    const selection = printOptions.selection;
    if (!canTakeWork()) {
      if (selection) throw new Error('当前无法领取打印任务，请刷新后重试');
      return [];
    }
    const list = (ids || []).map((id) => String(id)).filter(Boolean);
    if (!list.length) {
      throw new Error(mode === 'continue' ? '请先勾选要继续打印的任务' : '请先勾选要打印的任务');
    }
    if (selection && (mode !== 'begin' || list.length !== 1 ||
        !Array.isArray(selection.indexes) || !selection.indexes.length)) {
      throw new Error('请在单张工单中选择要打印的照片');
    }
    const reprint = Boolean(selection?.reprintRequestId);
    if (isPrinting()) throw new Error('正在打印中，请稍候');
    if (recoverySync) await recoverySync;
    assertNoRecovery(list);
    if (config.photoPrinters && hasUncertainOnPrinter(recovery, config.printer)) {
      throw new Error('默认打印机有出纸待核对，请先处理其中断工单');
    }

    const rows = mode === 'continue' || reprint
      ? [...queueRows, ...(printIssues?.list || []), ...localPrintIssues.values()]
      : queueRows;
    const byId = new Map(rows.map((row) => [String(row.id), row]));
    for (const id of list) {
      const row = byId.get(id);
      const status = row && row.status ? String(row.status) : '';
      const completed = Number(row && row.completedSheets) || 0;
      const total = Number(row && row.totalSheets) || 0;
      if (mode === 'continue') {
        if (status !== 'FAILED') {
          throw new Error(`任务 ${id} 状态为${status || '未知'}，只能继续打印失败任务`);
        }
        if (completed <= 0) {
          throw new Error(`任务 ${id} 无已完成进度，请先「标记未打印」后整单重打`);
        }
        if (total > 0 && completed >= total) {
          throw new Error(`任务 ${id} 进度已满，请「确认已打印」或「标记未打印」`);
        }
      } else if (reprint) {
        if (status && status !== 'PRINTED') throw new Error(`任务 ${id} 当前状态无法重打`);
      } else {
        if (status === 'FAILED' || status === 'PRINTED') {
          if (status === 'FAILED' && completed > 0) {
            throw new Error('有进度的失败单请点「继续打印」，或先「标记未打印」整单重打');
          }
          throw new Error('失败/已打印不能直接打印，请先「标记未打印」');
        }
        if (status && status !== 'QUEUED') {
          throw new Error(`任务 ${id} 状态为${status}，不能打印`);
        }
      }
    }

    const selectedConfig = config;
    const ignorePaperOut = Boolean(printOptions.ignorePaperOut);
    const paperOutConfirm = Boolean(printOptions.paperOutConfirm) && !ignorePaperOut;

    const ready = await assertSelectedPrinterReady({
      ignorePaperOut,
      paperOutConfirm,
      requireIdle: printOptions.requireIdle,
    });
    if (config !== selectedConfig) throw new Error('打印设置已变更，请刷新工单后重试');
    if (ready && ready.needConfirm) {
      return {
        needConfirm: true,
        mode,
        ids: list,
        reason: ready.reason,
        printers: ready.printers,
        message: ready.message,
      };
    }

    if (ignorePaperOut) {
      log(`[${new Date().toISOString()}] 用户确认忽略缺纸后${mode === 'continue' ? '继续打印' : '打印'}：${list.join('、')}`);
    }

    if (recoverySync) await recoverySync;
    if (config !== selectedConfig || isPrinting()) throw new Error('打印任务或设置已变更，请刷新后重试');
    assertNoRecovery(list);
    printBusy = true;
    phase = 'printing';
    emit();

    const results = [];
    const device = config.photoPrinters?.find(entry => entry.printer === config.printer);
    const targetConfig = device ? { ...config, ...device } : config;
    try {
      for (const id of list) {
        if (!canTakeWork()) {
          if (selection) throw new Error('打印设置已变化，请刷新后重试');
          break;
        }
        currentJob = { id, items: [] };
        emit();
        const job = selection ? await beginSelectedJob(config, id, selection)
          : mode === 'continue' ? await continueJob(config, id) : await beginJob(config, id);
        if (selection && (job?.status !== 'CLAIMED' || !Number.isInteger(job.attempt) || job.attempt < 1 ||
            !/^[1-9]\d*$/.test(String(job.id)) || (String(job.id) === id) === reprint ||
            job.totalSheets !== selection.indexes.length ||
            expandSheets(job.items || []).length !== selection.indexes.length)) {
          throw new Error('领取结果与选片不符，请核对打印队列');
        }
        const original = byId.get(id);
        const row = reprint && original
          ? { ...original, id: String(job.id), createdAt: job.createdAt }
          : original;
        currentJob = {
          id: job.id,
          items: job.items || [],
          printer: targetConfig.printer,
          row: printingRow(row, job, device),
        };
        emit();
        const result = await processClaimedJob(targetConfig, job, {
          skipPrint: Boolean(config.skipPrint),
          ignorePaperOut,
          recovery,
          row,
          onItemPrinted: updateCurrentProgress,
        });
        results.push(result);
        await finishPrintResult(result);
      }
    } catch (error) {
      if (currentJob?.row) {
        clearPrintRow(currentJob.id);
        localPrintIssues.set(String(currentJob.id), {
          ...currentJob.row,
          status: 'RESULT_UNCONFIRMED',
          errorReason: '打印结果未确认，请核对纸面和打印队列',
        });
      }
      throw error;
    } finally {
      currentJob = null;
      printBusy = false;
      phase = 'idle';
      emit();
      try {
        await refreshJobs();
      } catch {
        /* 列表刷新失败已记 lastError */
      }
    }
    return results;
  }

  function printingRow(row, job, device) {
    if (!options.includePrintIssues || !row) return null;
    return {
      ...row,
      status: 'PRINTING',
      completedSheets: job.completedSheets ?? row.completedSheets,
      totalSheets: job.totalSheets ?? row.totalSheets,
      ...(device ? { printer: device.printer, printerLocation: device.location } : {}),
      errorReason: '',
    };
  }

  async function printJobIds(ids, options = {}) {
    return runPrintPipeline(ids, 'begin', options);
  }

  /** 继续打印失败且有分张进度的任务，只打剩余张。 */
  async function continueJobIds(ids, options = {}) {
    return runPrintPipeline(ids, 'continue', options);
  }

  /** 将失败/已打印改回未打印，供自动或手动再打。 */
  async function markUnprinted(ids) {
    const list = (ids || []).map((id) => String(id)).filter(Boolean);
    if (!list.length) throw new Error('请先勾选失败或已打印的任务');
    if (isPrinting()) throw new Error('正在打印中，请稍候');
    assertNoRecovery(list);

    const byId = new Map((jobPage.list || []).map((row) => [String(row.id), row]));
    for (const id of list) {
      const row = byId.get(id);
      const status = row && row.status ? String(row.status) : '';
      if (status && status !== 'FAILED' && status !== 'PRINTED') {
        throw new Error(`任务 ${id} 状态为${status}，只能标记失败或已打印`);
      }
    }

    phase = 'listing';
    emit();
    try {
      await requeueJobs(config, list);
      if (options.includePrintIssues) list.forEach(clearPrintRow);
      lastError = '';
      log(`[${new Date().toISOString()}] 已标记 ${list.length} 单为未打印`);
      await refreshJobs();
      return list;
    } catch (error) {
      lastError = String(error.message || error).slice(0, 480);
      phase = 'error';
      log(`[${new Date().toISOString()}] 标记未打印失败：${lastError}`);
      emit();
      throw error;
    }
  }

  /** 店员核对纸面后，把失败/待核对任务确认为已打印；不触发打印。 */
  async function confirmPrinted(ids) {
    const list = (ids || []).map((id) => String(id)).filter(Boolean);
    if (!list.length) throw new Error('请先勾选失败或待核对的任务');
    if (isPrinting()) throw new Error('正在打印中，请稍候');
    assertNoRecovery(list);

    const byId = new Map((jobPage.list || []).map((row) => [String(row.id), row]));
    for (const id of list) {
      const row = byId.get(id);
      const status = row && row.status ? String(row.status) : '';
      if (status && status !== 'FAILED' && status !== 'UNKNOWN') {
        throw new Error(`任务 ${id} 状态为${status}，只能确认失败或待核对的任务已打印`);
      }
    }

    phase = 'listing';
    emit();
    try {
      await confirmPrintedJobs(config, list);
      if (options.includePrintIssues) list.forEach(clearPrintRow);
      lastError = '';
      log(`[${new Date().toISOString()}] 已确认 ${list.join('、')} 已打印`);
      await refreshJobs();
      return list;
    } catch (error) {
      lastError = String(error.message || error).slice(0, 480);
      phase = 'error';
      log(`[${new Date().toISOString()}] 确认已打印失败：${lastError}`);
      emit();
      throw error;
    }
  }

  function runAutoPrintCycle() {
    if (autoCycle) return autoCycle;
    if (!running || !autoPrint || printBusy || options.canTakeWork?.() === false) return Promise.resolve();
    const recoveryWake = autoWakePending;
    autoWakePending = false;
    clearTimeout(autoTimer);
    autoTimer = null;
    autoCycle = Promise.resolve().then(() => {
      if (!running || !autoPrint || printBusy || options.canTakeWork?.() === false) return;
      if (config.photoPrinters?.length && !config.skipPrint) return dispatchPhotoPrinters(config, recoveryWake);
      return pollSinglePrinter(recoveryWake);
    }).finally(() => {
      autoCycle = null;
      scheduleAuto();
    });
    return autoCycle;
  }

  function requestAutoPrintOnRecovery(printer) {
    if (!running || !autoPrint || config.skipPrint || options.canTakeWork?.() === false) return false;
    const enabled = config.photoPrinters
      ? config.photoPrinters.some(device => device.printer === printer && device.autoPrint)
      : config.printer === printer;
    if (!enabled) return false;
    if (resumeAutoPrinter?.(printer)) return true;
    autoWakePending = true;
    if (!autoCycle) scheduleAuto();
    return true;
  }

  async function pollSinglePrinter(recoveryWake) {
    const selectedConfig = config;
    const generation = stopBatchGeneration;
    try {
      if (recoveryWake && hasUncertainOnPrinter(recovery, config.printer)) {
        throw new Error('有出纸待核对，请先处理该设备的中断工单');
      }
      const page = await listJobs(config, {
        printStatus: 'UNPRINTED',
        pageNum: 1,
        pageSize: Math.min(50, jobQuery.pageSize || 20),
      });
      if (!running || !autoPrint || printBusy || generation !== stopBatchGeneration
          || options.canTakeWork?.() === false || config !== selectedConfig) return;
      const ids = (page && page.list ? page.list : [])
        .filter((row) => row && row.status === 'QUEUED' && !recovery?.jobs.has(String(row.id)))
        .map((row) => String(row.id));
      if (!ids.length) {
        lastError = '';
        phase = 'idle';
        emit();
        return [];
      }
      log(`[${new Date().toISOString()}] 自动打印：发现 ${ids.length} 单未打印`);
      return await runPrintPipeline(ids, 'begin', { requireIdle: recoveryWake }, page.list);
    } catch (error) {
      if (error.authorizationLost && config.token === selectedConfig.token) autoPrint = false;
      lastError = String(error.message || error).slice(0, 480);
      phase = 'error';
      log(`[${new Date().toISOString()}] 自动打印失败：${lastError}`);
      emit();
      throw error;
    }
  }

  async function dispatchPhotoPrinters(selectedConfig, recoveryWake) {
    const generation = stopBatchGeneration;
    const canClaim = () => running && autoPrint && !printBusy && generation === stopBatchGeneration
      && options.canTakeWork?.() !== false && config.photoPrinters === selectedConfig.photoPrinters;
    const devices = selectedConfig.photoPrinters.filter(device => device.autoPrint);
    const store = recovery;
    const results = [];
    // Serialize only queue selection. Downloading, output and result reporting run per device.
    let claiming = Promise.resolve();
    function takeNext() {
      const next = claiming.then(() => canClaim() ? claimJob(selectedConfig) : null);
      claiming = next.catch(() => {});
      return next;
    }
    if (recoverySync) await recoverySync;
    if (!canClaim()) return results;
    if (store?.error) throw new Error(store.error);
    async function ready(device, requireIdle = false) {
      if (hasUncertainOnPrinter(store, device.printer)) throw new Error('有出纸待核对，请先处理该设备的中断工单');
      if (!Array.isArray(selectedConfig.statusCommand)) throw new Error('缺少打印机状态检查');
      const snapshot = await probePrinter(selectedConfig, device.printer);
      if (requireIdle) assertIdleQueue(snapshot);
      const faults = printerFaults(snapshot);
      if (faults.length) throw new Error(`打印机未就绪（${faults.join('、')}）`);
      if (printerQueueBusy(snapshot)) throw new Error('系统队列有正在处理的打印作业');
      printerErrors.delete(device.printer);
    }
    async function workDevice(device, initialCheck) {
      const targetConfig = { ...selectedConfig, ...device };
      let active;
      try {
        await initialCheck();
        let firstJob = true;
        while (canClaim()) {
          parallelJobs.set(device.printer, {});
          if (!firstJob) await ready(device);
          firstJob = false;
          const job = await takeNext();
          if (job === null) {
            parallelJobs.delete(device.printer);
            emit();
            if (![...parallelJobs.values()].some(entry => entry.id) || !canClaim()) break;
            await waitForAutoDispatch(selectedConfig);
            continue;
          }
          if (!job?.id || job.status !== 'CLAIMED' || !Array.isArray(job.items) || !job.items.length) {
            throw new Error('服务端未返回有效的已领取工单');
          }
          const row = jobPage.list.find(entry => String(entry.id) === String(job.id)) || {
            id: job.id, createdAt: job.createdAt, cardTail: job.cardTail, contentSummary: '照片工单',
          };
          active = { id: job.id, items: job.items, row: printingRow(row, job, device) };
          parallelJobs.set(device.printer, active);
          phase = 'printing';
          emit();
          const result = await processClaimedJob(targetConfig, job, {
            recovery: store,
            row,
            onItemPrinted({ completedSheets, totalSheets }) {
              if (active.row) active.row = { ...active.row, completedSheets, totalSheets };
              emit();
            },
          });
          results.push(result);
          await finishPrintResult(result, active);
          active = null;
          if (result.state === 'FAILED') {
            printerErrors.set(device.printer, result.reason);
            break;
          }
        }
      } catch (error) {
        if (error.authorizationLost) autoPrint = false;
        if (active?.row) {
          clearPrintRow(active.id);
          localPrintIssues.set(String(active.id), { ...active.row, status: 'RESULT_UNCONFIRMED',
            errorReason: '打印结果未确认，请核对纸面和打印队列' });
        }
        printerErrors.set(device.printer, String(error.message).slice(0, 320));
        log(`[${new Date().toISOString()}] ${device.printer}：${error.message}`);
      } finally {
        parallelJobs.delete(device.printer);
        if (!isPrinting() && running) phase = 'idle';
        emit();
      }
    }

    const workers = new Map();
    function launch(device, initialCheck) {
      if (!canClaim() || workers.has(device.printer)) return false;
      parallelJobs.set(device.printer, {});
      const work = workDevice(device, initialCheck).finally(() => workers.delete(device.printer));
      workers.set(device.printer, work);
      return true;
    }
    const initialChecks = Promise.allSettled(devices.map(device => ready(device, recoveryWake)));
    devices.forEach((device, index) => launch(device, async () => {
      const result = (await initialChecks)[index];
      if (result.status === 'rejected') throw result.reason;
    }));
    resumeAutoPrinter = printer => {
      const device = devices.find(entry => entry.printer === printer);
      return device && (workers.has(printer) || launch(device, () => ready(device, true)));
    };
    try {
      while (workers.size) await Promise.race(workers.values());
    } finally {
      resumeAutoPrinter = undefined;
    }
    if (running) await refreshJobs().catch(() => {});
    if (printerErrors.size) lastError = [...printerErrors].map(([name, error]) => `${name}：${error}`).join('；').slice(0, 480);
    emit();
    return results;
  }

  function waitForAutoDispatch(selectedConfig) {
    const delay = Math.max(5000, Math.min(selectedConfig.listRefreshMs, selectedConfig.autoPrintMs));
    return new Promise(resolve => {
      const wake = () => {
        clearTimeout(timer);
        idleAutoWakeups.delete(wake);
        resolve();
      };
      const timer = setTimeout(wake, delay);
      idleAutoWakeups.add(wake);
    });
  }

  function scheduleAuto() {
    if (autoTimer) {
      clearTimeout(autoTimer);
      autoTimer = null;
    }
    if (!running || !autoPrint || autoCycle) return;
    const delay = autoWakePending
      ? (printBusy ? 5000 : 0)
      : Math.max(5000, Number(config.autoPrintMs) || 300000);
    autoTimer = setTimeout(() => {
      autoTimer = null;
      runAutoPrintCycle()
        .catch(() => {})
        .finally(() => { if (!autoTimer) scheduleAuto(); });
    }, delay);
    if (typeof autoTimer.unref === 'function') autoTimer.unref();
  }

  function scheduleListRefresh() {
    if (listTimer) {
      clearTimeout(listTimer);
      listTimer = null;
    }
    if (!running) return;
    const delay = Math.max(5000, Number(config.listRefreshMs) || 30000);
    listTimer = setTimeout(() => {
      listTimer = null;
      refreshJobs()
        .catch(() => {})
        .finally(() => scheduleListRefresh());
    }, delay);
    if (typeof listTimer.unref === 'function') listTimer.unref();
  }

  function start() {
    if (running) return;
    running = true;
    phase = 'idle';
    emit();
    refreshJobs().catch(() => {});
    scheduleListRefresh();
    scheduleAuto();
  }

  function stop() {
    running = false;
    autoWakePending = false;
    stopBatchGeneration += 1;
    for (const wake of idleAutoWakeups) wake();
    if (autoTimer) {
      clearTimeout(autoTimer);
      autoTimer = null;
    }
    if (listTimer) {
      clearTimeout(listTimer);
      listTimer = null;
    }
    phase = 'stopped';
    emit();
  }

  return {
    start,
    stop,
    setConfig,
    setAutoPrint,
    setJobQuery,
    refreshJobs,
    printJobIds,
    continueJobIds,
    recoveryDetails,
    recoverPrintJob,
    markUnprinted,
    confirmPrinted,
    runAutoPrintCycle,
    requestAutoPrintOnRecovery,
    getState,
    get recovering() {
      return recoverySync !== null;
    },
    get config() {
      return config;
    },
    get autoPrint() {
      return autoPrint;
    },
  };
}

module.exports = { createScheduler };
