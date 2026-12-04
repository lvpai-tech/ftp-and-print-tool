'use strict';

/**
 * 打印代理运行时：配置、单实例锁、调度、历史、日志。
 * CLI 与 Electron 共用，避免两套逻辑。
 */
const { loadConfig, resolveConfigPath, saveConfig: writeConfig, redactConfig, normalizeConfig, toWritableConfig } = require('./config');
const { createHistory } = require('./history');
const { createLogBuffer } = require('./log-buffer');
const { createScheduler } = require('./scheduler');
const { acquireLock } = require('./single-instance');
const { createPrinterMonitor } = require('./printer-monitor');
const { createPrinterDiagnostics, formatPrinterDiagnostic } = require('./printer-diagnostics');

const ZIP_DOWNLOAD_CONCURRENCY = 6;
const ZIP_DOWNLOAD_IDLE_MS = 45000;
const ZIP_DOWNLOAD_LIMIT_MS = 10 * 60 * 1000;
const ZIP_RETRY_HTTP_STATUS = new Set([408, 500, 502, 503, 504]);
const ZIP_RETRY_NETWORK_CODES = new Set([
  'EAI_AGAIN', 'ECONNREFUSED', 'ECONNRESET', 'EPIPE', 'ETIMEDOUT',
  'UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_HEADERS_TIMEOUT', 'UND_ERR_BODY_TIMEOUT', 'UND_ERR_SOCKET',
]);

async function downloadZipImage(config, item, signal) {
  const { downloadFile, downloadSignedFile } = require('./api');
  for (let attempt = 0; ; attempt += 1) {
    const idle = new AbortController();
    const timeout = setTimeout(() => idle.abort(), ZIP_DOWNLOAD_IDLE_MS).unref();
    try {
      const requestSignal = AbortSignal.any([signal, idle.signal]);
      const activity = () => timeout.refresh();
      return await (item.source === 'COS'
        ? downloadSignedFile(item.url, requestSignal, activity)
        : downloadFile(config, item.url, requestSignal, activity));
    } catch (error) {
      signal.throwIfAborted();
      const retryable = idle.signal.aborted || ZIP_RETRY_HTTP_STATUS.has(error.httpStatus)
        || ZIP_RETRY_NETWORK_CODES.has(error.cause?.code);
      if (retryable && attempt === 0) continue;
      if (idle.signal.aborted) throw new Error(`第 ${item.index} 张图片连续 45 秒未收到数据，请重试`);
      throw new Error(`第 ${item.index} 张图片下载失败${error.httpStatus ? `（HTTP ${error.httpStatus}）` : ''}，请重试`);
    } finally {
      clearTimeout(timeout);
    }
  }
}

/**
 * @param {object} options
 * @param {string} [options.configPath]
 * @param {boolean} [options.skipLock]
 * @param {(title:string, body:string)=>void} [options.notify]
 */
async function createRuntime(options = {}) {
  const configPathArg = options.configPath;
  const saveConfig = next => writeConfig(next, next.configPath, options.transformSavedConfig);
  const withAuthorization = config => options.authorizeRequest
    ? { ...config, authorizeRequest: options.authorizeRequest } : config;
  let config = withAuthorization(loadConfig({ configPath: configPathArg, lockDir: options.lockDir, transformRaw: options.transformRaw }));
  if (options.forceManualStart) config.autoPrint = false;
  let lock = null;
  if (!options.skipLock) {
    try {
      lock = acquireLock(config.lockDir);
    } catch (error) {
      if (error.code === 'ELOCKED') {
        const err = new Error(error.message);
        err.code = 'ELOCKED';
        throw err;
      }
      throw error;
    }
  }

  const history = createHistory(config.historyLimit);
  const logs = createLogBuffer(500);
  const diagnostics = options.printerDiagnostics ? createPrinterDiagnostics(config.lockDir) : null;
  let warnedDiagnostics = false;
  try {
    for (const event of diagnostics?.recent() ?? []) {
      logs.append(formatPrinterDiagnostic(event), 'info', event.at);
    }
  } catch {
    warnDiagnostics();
  }
  const runtime = {
    config,
    lock,
    history,
    logs,
    scheduler: null,
    setConfig(next) {
      runtime.config = observedConfig(withAuthorization(next));
      printerMonitor.reset();
      if (runtime.scheduler) runtime.scheduler.setConfig(runtime.config);
    },
    getConfig() {
      return runtime.config;
    },
  };

  function printerDiagnostic(action, printer, reading) {
    const statusCommand = runtime.config.statusCommand || [];
    const adapter = statusCommand.includes('{winPrint}') ? 'Win32'
      : statusCommand.some(part => part.endsWith('printer-status.ps1')) ? 'PowerShell'
      : statusCommand.some(part => part.endsWith('mac-printer.js')) ? 'CUPS' : '自定义';
    return {
      action, printer, adapter, status: reading.status, reasonCode: reading.reasonCode,
      reportedFlags: reading.reportedFlags, elapsedMs: reading.elapsedMs, driver: reading.driver,
      portType: reading.portType, version: process.env.LVPAI_WORKSTATION_VERSION,
    };
  }

  const printerMonitor = createPrinterMonitor({
    getConfig: () => runtime.config,
    canPoll(printer) {
      const { manualPrintBusy, occupiedPrinters } = scheduler.getState();
      return !manualPrintBusy && !occupiedPrinters.includes(printer)
        && options.canPollPrinters?.() !== false;
    },
    onChange() { options.onStateChange?.(scheduler.getState()); },
    onRecovery(printer) { return scheduler.requestAutoPrintOnRecovery(printer); },
    report(action, printer, reading) {
      const event = printerDiagnostic(action, printer, reading);
      logLine(formatPrinterDiagnostic(event));
      try { diagnostics?.append(event); } catch { warnDiagnostics(); }
    },
  });

  function observedConfig(next) {
    const observed = {
      ...next,
      observePrinter(printer, raw, readingId, elapsedMs) {
        if (runtime.config === observed) printerMonitor.observe(printer, raw, readingId, elapsedMs);
      },
    };
    return observed;
  }
  runtime.config = observedConfig(runtime.config);

  function logLine(message, level) {
    const text = String(message);
    logs.append(text, level || 'info');
    if (typeof options.onLog === 'function') options.onLog(text, level);
  }

  function warnDiagnostics() {
    if (warnedDiagnostics) return;
    warnedDiagnostics = true;
    logLine('打印机诊断记录无法读写，当前运行日志仍可查看', 'warn');
  }

  const scheduler = createScheduler({
    config: runtime.config,
    includePrintIssues: options.includePrintIssues,
    canTakeWork: options.canTakeWork,
    history,
    autoPrint: Boolean(runtime.config.autoPrint),
    log: (msg) => logLine(msg, 'info'),
    notify(result) {
      if (typeof options.notify === 'function') {
        if (result.state === 'PRINTED') {
          options.notify('打印完成', `任务 ${result.jobId}`);
        } else if (result.state === 'FAILED' || result.state === 'ERROR') {
          options.notify('打印失败', `任务 ${result.jobId || ''} ${result.reason || ''}`.trim());
        }
      }
    },
    onStateChange(state) {
      printerMonitor.setAutoPolling(Boolean(state.running && state.autoPrint && options.canTakeWork?.() !== false));
      if (typeof options.onStateChange === 'function') options.onStateChange(state);
    },
  });
  runtime.scheduler = scheduler;

  logLine(`配置 ${runtime.config.configPath}`, 'info');
  if (lock) logLine(`单实例锁 ${lock.lockPath}`, 'info');
  logLine(
    runtime.config.autoPrint
      ? `自动打印开（每 ${Math.round((runtime.config.autoPrintMs || 300000) / 60000)} 分钟拉未打印）`
      : '自动打印关（在线列表勾选后打印）',
    'info',
  );
  if (runtime.config.skipPrint) {
    logLine('skipPrint：下载与回报照常，不调本机打印机', 'warn');
  } else if (!runtime.config.statusCommand) {
    logLine('未配置打印机状态检查（statusCommand）：缺纸、卡纸不会被拦截，打印命令受理即报已打印', 'warn');
  }

  function snapshot() {
    return {
      state: { ...scheduler.getState(), printerStates: printerMonitor.snapshot() },
      config: redactConfig(runtime.getConfig()),
      history: history.list(),
      logs: logs.list(),
    };
  }

  function readPrinterDiagnostics() {
    const queues = printerMonitor.snapshot();
    const names = new Set(queues.map(queue => queue.printer));
    const lines = [`生成于 ${new Date().toISOString()} · 自动打印${scheduler.autoPrint ? '开启' : '关闭'}`];
    for (const queue of queues) {
      const time = queue.checkedAt == null ? '尚未检测' : new Date(queue.checkedAt).toISOString();
      lines.push(`${time}  ${formatPrinterDiagnostic(printerDiagnostic('当前状态', queue.printer, queue))}`);
    }
    try {
      for (const event of diagnostics?.recent() ?? []) {
        if (names.has(event.printer)) lines.push(`${event.at}  ${formatPrinterDiagnostic(event)}`);
      }
    } catch {
      warnDiagnostics();
      lines.push('历史诊断读取失败');
    }
    return lines.join('\n');
  }

  async function setAutoPrint(enabled) {
    const on = scheduler.setAutoPrint(enabled);
    const current = toWritableConfig(runtime.getConfig());
    const next = normalizeConfig({ ...current, autoPrint: on }, {
      configPath: runtime.getConfig().configPath,
      scriptDir: runtime.getConfig().scriptDir,
    });
    saveConfig(next);
    runtime.setConfig(next);
    return snapshot();
  }

  /**
   * 勾选打印。手动路径默认 paperOutConfirm：仅缺纸时返回 needConfirm，确认后再带 ignorePaperOut。
   * @param {string[]} ids
   * @param {{ignorePaperOut?:boolean}} [options]
   */
  async function printJobs(ids, options = {}) {
    const result = await scheduler.printJobIds(ids || [], {
      paperOutConfirm: true,
      ignorePaperOut: Boolean(options && options.ignorePaperOut),
      selection: options?.selection,
    });
    if (result && result.needConfirm) {
      return {
        ...snapshot(),
        needConfirm: true,
        mode: 'begin',
        ids: result.ids,
        printers: result.printers,
        reason: result.reason,
        message: result.message,
      };
    }
    return snapshot();
  }

  /**
   * 继续打印。手动路径默认 paperOutConfirm：仅缺纸时返回 needConfirm。
   * @param {string[]} ids
   * @param {{ignorePaperOut?:boolean}} [options]
   */
  async function continueJobs(ids, options = {}) {
    const result = await scheduler.continueJobIds(ids || [], {
      paperOutConfirm: true,
      ignorePaperOut: Boolean(options && options.ignorePaperOut),
    });
    if (result && result.needConfirm) {
      return {
        ...snapshot(),
        needConfirm: true,
        mode: 'continue',
        ids: result.ids,
        printers: result.printers,
        reason: result.reason,
        message: result.message,
      };
    }
    return snapshot();
  }

  async function markUnprinted(ids) {
    await scheduler.markUnprinted(ids || []);
    return snapshot();
  }

  async function confirmPrinted(ids) {
    await scheduler.confirmPrinted(ids || []);
    return snapshot();
  }

  async function queryJobs(patch) {
    await scheduler.setJobQuery(patch || {});
    return snapshot();
  }

  async function refreshJobs() {
    await scheduler.refreshJobs();
    return snapshot();
  }

  async function retryGenerationImage(receiptId, taskId) {
    await require('./api').retryGenerationImage(runtime.getConfig(), receiptId, taskId);
    return refreshJobs();
  }

  function checkGenerationImage(receiptId, taskId, requestId) {
    return require('./api').checkGenerationImage(runtime.getConfig(), receiptId, taskId, requestId);
  }

  function latestGenerationCheck(receiptId, taskId) {
    return require('./api').latestGenerationCheck(runtime.getConfig(), receiptId, taskId);
  }

  /** 打前核对：拉条目清单（不含图片字节）。 */
  async function previewJob(jobId, signal) {
    const { previewJob } = require('./api');
    const reprint = signal === true;
    const job = await previewJob(runtime.getConfig(), jobId, reprint ? undefined : signal, reprint);
    if (!job || !job.id) throw new Error('任务预览失败：未返回任务');
    return {
      id: String(job.id),
      selectionRevision: job.selectionRevision,
      totalSheets: job.totalSheets,
      items: (job.items || []).map((item, index) => ({
        index: index + 1,
        kind: item.kind || '',
        label: item.label || item.kind || '',
        copies: item.copies != null ? item.copies : 1,
        fileUrl: item.fileUrl || '',
      })),
    };
  }

  /** 打前核对：主进程持有设备凭据，渲染端只收到短期图片链接。 */
  async function previewJobImage(fileUrl) {
    const { callJson, generatingThumbnailPath } = require('./api');
    if (typeof fileUrl !== 'string' || !fileUrl.startsWith('/print-agents/')) {
      throw new Error('预览地址无效');
    }
    const previewUrl = new URL(fileUrl, 'http://print.local');
    const generating = generatingThumbnailPath.test(previewUrl.pathname);
    if (!generating && !/^\/print-agents\/jobs\/[1-9]\d*\/preview-files\/(PHOTO|WORK|COVER)\/[1-9]\d*$/.test(previewUrl.pathname)) {
      throw new Error('预览地址无效');
    }
    const small = previewUrl.searchParams.get('thumbnail') === 'true';
    const route = generating
      ? previewUrl.pathname + '/url'
      : previewUrl.pathname.replace('/preview-files/', '/preview-thumbnails/') + `/url?width=${small ? 160 : 1200}`;
    const config = runtime.getConfig();
    for (let attempt = 0; attempt < 8; attempt += 1) {
      const preview = await callJson(config, 'GET', route);
      if (preview?.status === 'READY' && Date.parse(preview.expiresAt) > Date.now()) {
        const url = new URL(preview.url);
        if (url.protocol === 'https:' && !url.username && !url.password && !url.hash) {
          return { url: url.href, expiresAt: preview.expiresAt };
        }
      }
      const retry = preview?.retryAfterMs;
      if (preview?.status !== 'PREPARING' || !Number.isInteger(retry) || retry < 800 || retry > 5000) {
        throw new Error('预览链接响应无效');
      }
      if (attempt < 7) await new Promise(resolve => setTimeout(resolve, retry));
    }
    throw new Error('图片正在准备，请稍后重试');
  }

  /**
   * 详情试打印：只打当前预览张，本机出纸，不占单、不回写任务状态。
   * 仅缺纸且未确认时返回 needConfirm，由界面弹窗后带 ignorePaperOut 再调。
   * @param {{kind:string,label?:string,fileUrl:string,copies?:number}} item
   * @param {{ignorePaperOut?:boolean}} [options]
   */
  async function trialPrintItem(item, options = {}) {
    const fs = require('node:fs');
    const os = require('node:os');
    const path = require('node:path');
    const { downloadFile } = require('./api');
    const { resolvePrinter, runPrintCommand } = require('./print');
    const {
      probePrinter,
      printerFaults,
      filterPrinterFaults,
      isOnlyPaperOut,
      assertPrinterReady,
    } = require('./printer-status');
    if (!item || typeof item !== 'object') throw new Error('试打印条目无效');
    const fileUrl = item.fileUrl;
    if (!fileUrl || typeof fileUrl !== 'string' || !fileUrl.startsWith('/print-agents/jobs/')) {
      throw new Error('试打印地址无效');
    }
    if (!fileUrl.includes('/preview-files/')) {
      throw new Error('试打印只能使用 preview-files 地址');
    }
    const kind = String(item.kind || '').trim();
    if (!kind) throw new Error('试打印缺少 kind');
    const ignorePaperOut = Boolean(options && options.ignorePaperOut);
    const config = runtime.getConfig();
    const printer = resolvePrinter(config, kind);
    const label = item.label || kind;
    if (Array.isArray(config.statusCommand) && !config.skipPrint) {
      if (!ignorePaperOut) {
        const snapshot = await probePrinter(config, printer);
        const faults = printerFaults(snapshot);
        if (isOnlyPaperOut(faults)) {
          return {
            needConfirm: true,
            kind,
            printer,
            label,
            reason: '缺纸',
            message: `打印机 ${printer} 驱动报告缺纸；若纸匣有纸，可能是误报。`,
          };
        }
        const blocking = filterPrinterFaults(faults, {});
        if (blocking.length) {
          const error = new Error(`打印机未就绪：${printer}（${blocking.join('、')}）`);
          if (blocking.includes('离线')) error.offlinePrinter = printer;
          throw error;
        }
      } else {
        await assertPrinterReady(config, printer, { ignorePaperOut: true });
        logLine(`用户确认忽略缺纸后试打印：${label} → ${printer}`, 'warn');
      }
    }
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'print-trial-'));
    try {
      const { buffer, contentType } = await downloadFile(config, fileUrl);
      const extension = String(contentType || '').includes('png') ? '.png' : '.jpg';
      const file = path.join(directory, `trial-${kind}${extension}`);
      fs.writeFileSync(file, buffer);
      if (config.skipPrint) {
        logLine(`试打印跳过出纸（skipPrint）：${label} → ${printer}`, 'info');
        return { skipped: true, kind, printer, label, bytes: buffer.length };
      }
      await runPrintCommand(config, { kind, copies: 1, label }, file, printer);
      logLine(`试打印已受理：${label} → ${printer}`, 'info');
      return { skipped: false, kind, printer, label, bytes: buffer.length, ignoredPaperOut: ignorePaperOut };
    } finally {
      try {
        fs.rmSync(directory, { recursive: true, force: true });
      } catch {
        /* ignore */
      }
    }
  }

  /**
   * 打前/手动打印：把本单全部图片打成 ZIP 写到本地。
   * @param {string|number} jobId
   * @param {string} targetPath 用户选定的 .zip 路径
   * @param {function} onProgress 已收齐的图片数与保存状态
   */
  async function downloadJobZip(jobId, targetPath, onProgress) {
    const path = require('path');
    const { callJson } = require('./api');
    const { writeStoreZipFile } = require('./zip-store.cjs');
    if (!targetPath || typeof targetPath !== 'string' || !targetPath.toLowerCase().endsWith('.zip')) {
      throw new Error('请选择以 .zip 结尾的保存路径');
    }
    if (!/^[1-9]\d*$/.test(String(jobId))) throw new Error('打印工单编号无效');
    const deadline = AbortSignal.timeout(ZIP_DOWNLOAD_LIMIT_MS);
    let total = 0;
    let completed = 0;
    try {
      const manifestDeadline = AbortSignal.timeout(30000);
      const config = runtime.getConfig();
      const manifest = await callJson(config, 'GET', `/print-agents/jobs/${jobId}/zip-manifest`, undefined,
        AbortSignal.any([deadline, manifestDeadline])).catch(error => {
        if (manifestDeadline.aborted && !deadline.aborted) throw new Error('读取工单下载清单超时，请重试');
        throw error;
      });
      if (manifest?.id !== String(jobId) || !Array.isArray(manifest.items) || !manifest.items.length) {
        throw new Error('工单下载清单不完整');
      }
      total = manifest.items.length;
      const gatewayPath = new RegExp(`^/print-agents/jobs/${jobId}/preview-files/(COVER|PHOTO|WORK)/[1-9]\\d*$`);
      for (const [index, item] of manifest.items.entries()) {
        const url = typeof item?.url === 'string' ? URL.parse(item.url) : null;
        const valid = typeof item?.kind === 'string' && item.kind && typeof item.url === 'string' && (
          item.source === 'GATEWAY' && gatewayPath.test(item.url) ||
          item.source === 'COS' && url?.protocol === 'https:' && url.hostname && !url.username &&
            !url.password && !url.hash && Date.parse(item.expiresAt) > Date.now());
        if (!valid) {
          throw new Error(`第 ${index + 1} 张图片的下载链接无效或已过期`);
        }
      }
      const failure = new AbortController();
      const signal = AbortSignal.any([deadline, failure.signal]);
      const entries = new Array(total);
      let next = 0;
      onProgress?.({ completed, total, saving: false });

      async function downloadNextImages() {
        try {
          while (!signal.aborted && next < total) {
            const index = next++;
            const item = { ...manifest.items[index], index: index + 1 };
            const { buffer, contentType } = await downloadZipImage(config, item, signal);
            signal.throwIfAborted();
            const mime = contentType.split(';')[0].trim().toLowerCase();
            if (!buffer.length || !['image/jpeg', 'image/png'].includes(mime)) {
              throw new Error(`第 ${item.index} 张图片的下载内容无效`);
            }
            const ext = mime === 'image/png' ? '.png' : '.jpg';
            const kind = item.kind.replace(/[^\w\u4e00-\u9fff-]+/g, '_');
            const name = `${String(item.index).padStart(2, '0')}-${kind}${ext}`;
            entries[index] = { name, data: buffer };
            logLine(`ZIP 已收录 ${name}（${buffer.length} 字节）`, 'info');
            completed += 1;
            onProgress?.({ completed, total, saving: false });
          }
        } catch (error) {
          failure.abort(error);
        }
      }

      await Promise.all(Array.from({ length: Math.min(ZIP_DOWNLOAD_CONCURRENCY, total) }, downloadNextImages));
      signal.throwIfAborted();
      onProgress?.({ completed, total, saving: true });
      const destination = path.resolve(targetPath);
      writeStoreZipFile(destination, entries);
      logLine(`任务 ${manifest.id} 已打包 ${total} 张 → ${targetPath}`, 'info');
      return { jobId: manifest.id, count: total, path: destination };
    } catch (error) {
      if (deadline.aborted) throw new Error(`下载 ZIP 超时（已下载 ${completed} / ${total} 张），请重试`);
      throw error;
    }
  }

  function assertCanSwitchScenic() {
    const state = scheduler.getState();
    if (state.printBusy) throw new Error('正在打印，请完成后再切换景区');
    if (state.autoPrint) throw new Error('请先关闭自动打印再切换景区');
  }

  function withNorm(patch) {
    return normalizeConfig({
      ...toWritableConfig(runtime.getConfig()),
      ...patch,
      base: runtime.getConfig().base || require('./config').DEFAULT_OPERATION_BASE,
    }, {
      configPath: runtime.getConfig().configPath,
      scriptDir: runtime.getConfig().scriptDir,
    });
  }

  async function bindToken(token) {
    const { fetchMe } = require('./api');
    const me = await fetchMe({ base: runtime.getConfig().base, token, authorizeRequest: options.authorizeRequest });
    if (!me || !me.scenicId) throw new Error('密钥校验失败：未返回景区信息');
    const ids = Array.isArray(me.scenicIds) && me.scenicIds.length
      ? me.scenicIds.map((id) => String(id))
      : [String(me.scenicId)];
    return {
      token,
      scenicIds: ids,
      scenicName: me.scenicName || '',
      scenicCode: me.scenicCode || '',
    };
  }

  function syncActiveProfile(writable, bound) {
    const profiles = (writable.scenicProfiles || []).map((p) => ({ ...p }));
    const activeId = writable.activeScenicProfileId || (profiles[0] && profiles[0].id);
    const index = profiles.findIndex((p) => p.id === activeId);
    if (index < 0) throw new Error('当前激活景区档案不存在');
    profiles[index] = { ...profiles[index], ...bound };
    return {
      ...writable,
      ...bound,
      scenicProfiles: profiles,
      activeScenicProfileId: profiles[index].id,
    };
  }

  async function applyConfigPatch(body) {
    const current = toWritableConfig(runtime.getConfig());
    let merged = {
      ...current,
      ...body,
      token: body.token && String(body.token).trim()
        ? String(body.token).trim()
        : current.token,
      base: current.base || require('./config').DEFAULT_OPERATION_BASE,
      scenicProfiles: body.scenicProfiles || current.scenicProfiles,
      activeScenicProfileId: body.activeScenicProfileId || current.activeScenicProfileId,
    };
    if (body.token && String(body.token).trim()) {
      const bound = await bindToken(String(body.token).trim());
      merged = syncActiveProfile(merged, bound);
      logLine(`密钥已绑定景区 ${bound.scenicName || bound.scenicIds[0]}`, 'info');
    }
    const next = normalizeConfig(merged, {
      configPath: runtime.getConfig().configPath,
      scriptDir: runtime.getConfig().scriptDir,
    });
    saveConfig(next);
    runtime.setConfig(next);
    logLine('配置已保存并热加载', 'info');
    return redactConfig(next);
  }

  async function addScenicProfile(body = {}) {
    const token = String(body.token || '').trim();
    if (!token) throw new Error('缺少打印设备凭据');
    const current = toWritableConfig(runtime.getConfig());
    const assignedId = String(body.id || '');
    if (assignedId && current.scenicProfiles.some(profile => profile.id === assignedId && profile.token === token)) {
      return snapshot();
    }
    if ((current.scenicProfiles || []).some((p) => p.token === token)) {
      throw new Error('该密钥已在档案列表中');
    }
    const bound = await bindToken(token);
    if (body.scenicId && !bound.scenicIds.includes(body.scenicId)) {
      throw new Error('该打印密钥不属于此机位的景区');
    }
    const id = assignedId || `scenic-${Date.now()}`;
    const replaces = assignedId
      ? current.scenicProfiles.filter(profile => profile.scenicIds.some(id => bound.scenicIds.includes(id)))
      : [];
    const activeReplaced = replaces.some(profile => profile.id === current.activeScenicProfileId);
    const profiles = [...current.scenicProfiles.filter(profile => !replaces.includes(profile)), { id, ...bound }];
    const activate = Boolean(body.activate) || activeReplaced || profiles.length === 1;
    if (activate) assertCanSwitchScenic();
    const next = withNorm({
      scenicProfiles: profiles,
      activeScenicProfileId: activate ? id : current.activeScenicProfileId,
      ...(activate ? bound : {}),
    });
    saveConfig(next);
    runtime.setConfig(next);
    logLine(`已添加景区档案 ${bound.scenicName || id}${activate ? '（已激活）' : ''}`, 'info');
    return snapshot();
  }

  async function activateScenicProfile(body = {}) {
    assertCanSwitchScenic();
    const id = String(body.id || '').trim();
    if (!id) throw new Error('请指定要激活的景区档案');
    const original = runtime.getConfig();
    const current = toWritableConfig(original);
    const profile = (current.scenicProfiles || []).find((p) => p.id === id);
    if (!profile) throw new Error('景区档案不存在');
    const bound = await bindToken(profile.token);
    assertCanSwitchScenic();
    if (runtime.getConfig() !== original) throw new Error('景区档案已更新，请重试');
    const next = withNorm({
      activeScenicProfileId: id,
      scenicProfiles: current.scenicProfiles.map((entry) => entry.id === id ? { id, ...bound } : entry),
    });
    saveConfig(next);
    runtime.setConfig(next);
    await scheduler.refreshJobs().catch((error) => {
      logLine(`切换景区后刷新列表失败：${error.message}`, 'warn');
    });
    logLine(`已切换景区 ${next.scenicName || id}`, 'info');
    return snapshot();
  }

  async function deleteScenicProfile(body = {}) {
    assertCanSwitchScenic();
    const id = String(body.id || '').trim();
    if (!id) throw new Error('请指定要删除的景区档案');
    const current = toWritableConfig(runtime.getConfig());
    const profiles = current.scenicProfiles || [];
    if (profiles.length <= 1) throw new Error('至少保留一个景区档案');
    if (current.activeScenicProfileId === id) {
      throw new Error('不能删除当前激活的景区，请先切换到其他景区');
    }
    const next = withNorm({
      scenicProfiles: profiles.filter((p) => p.id !== id),
      activeScenicProfileId: current.activeScenicProfileId,
    });
    saveConfig(next);
    runtime.setConfig(next);
    logLine(`已删除景区档案 ${id}`, 'info');
    return snapshot();
  }

  async function updateScenicProfile(body = {}) {
    const id = String(body.id || '').trim();
    if (!id) throw new Error('请指定要更新的景区档案');
    const token = String(body.token || '').trim();
    if (!token) throw new Error('请输入景区打印密钥');
    const current = toWritableConfig(runtime.getConfig());
    const profiles = (current.scenicProfiles || []).slice();
    const index = profiles.findIndex((p) => p.id === id);
    if (index < 0) throw new Error('景区档案不存在');
    if (current.activeScenicProfileId === id) assertCanSwitchScenic();
    const bound = await bindToken(token);
    profiles[index] = { id, ...bound };
    const next = withNorm({
      scenicProfiles: profiles,
      activeScenicProfileId: current.activeScenicProfileId,
      ...(current.activeScenicProfileId === id ? bound : {}),
    });
    saveConfig(next);
    runtime.setConfig(next);
    logLine(`已更新景区档案 ${bound.scenicName || id}`, 'info');
    return snapshot();
  }

  function reloadFromDisk() {
    const next = loadConfig({
      configPath: runtime.getConfig().configPath || resolveConfigPath(configPathArg),
    });
    runtime.setConfig(next);
    logLine('已从磁盘重载配置', 'info');
    return next;
  }

  function start() {
    scheduler.start();
    logLine('代理已启动', 'info');
  }

  function stop() {
    scheduler.stop();
    printerMonitor.setVisible(false);
    if (lock && typeof lock.release === 'function') {
      try {
        lock.release();
      } catch {
        /* ignore */
      }
    }
    logLine('代理已停止', 'warn');
  }

  return {
    runtime,
    scheduler,
    history,
    logs,
    snapshot,
    applyConfigPatch,
    addScenicProfile,
    activateScenicProfile,
    deleteScenicProfile,
    updateScenicProfile,
    reloadFromDisk,
    setAutoPrint,
    printJobs,
    continueJobs,
    markUnprinted,
    confirmPrinted,
    queryJobs,
    refreshJobs,
    retryGenerationImage,
    checkGenerationImage,
    latestGenerationCheck,
    previewJob,
    previewJobImage,
    trialPrintItem,
    refreshPrinterStatus: printerMonitor.recheck,
    readPrinterDiagnostics,
    setPrinterStatusVisible: printerMonitor.setVisible,
    downloadJobZip,
    start,
    stop,
    logLine,
  };
}

module.exports = { createRuntime };
