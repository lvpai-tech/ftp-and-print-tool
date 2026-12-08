'use strict';

/** Flutter 私有 stdio 桥：不开放端口，复用现有打印内核及结果恢复协议。 */
const fs = require('node:fs');
const path = require('node:path');
const readline = require('node:readline');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { createRuntime } = require('./runtime');
const { normalizeConfig, saveConfig, DEFAULT_OPERATION_BASE } = require('./config');
const { acquireLock, isPidAlive } = require('./single-instance');
const { fetchMe, listBatchStations, listPhotoBatches, correctPhotoBatch, removeBatchPhoto,
  getBatchPhotoCapture, sendCrashReport, previewPhotoBatchSplit, savePhotoBatchSplit, movePhotoBatchPhoto,
  removePhotoBatch } = require('./api');
const { CUPS_SOCKET } = require('./mac-printer');
const { callWindowsPrinter } = require('./windows-printer');

const execute = promisify(execFile);

/** 查询真实系统打印机；失败显式上报，不返回假列表。 */
async function listPrinters({ includeDrivers = false } = {}) {
  if (process.platform === 'win32') {
    const printers = await callWindowsPrinter(['list']);
    return includeDrivers ? printers : printers.map(printer => printer.Name);
  }
  if (process.platform === 'darwin') {
    const { stdout } = await execute('/usr/bin/lpstat', ['-e'], {
      timeout: 20000, env: { ...process.env, CUPS_SERVER: CUPS_SOCKET },
    });
    return stdout.split(/\r?\n/).map((name) => name.trim()).filter(Boolean);
  }
  throw new Error('当前仅支持 Windows / macOS 打印机');
}

/** 同一时刻只执行一个业务变更；查询快照不被长时间打印阻塞。 */
async function serve({ input = process.stdin, send, configPath, root, workstationPid }) {
  if (!configPath) throw new Error('缺少独立配置路径 PRINT_AGENT_CONFIG');
  // 首次配置也持锁，避免两个未配置窗口同时校验并覆盖同一配置。
  const lock = acquireLock(path.join(path.dirname(configPath), '.runtime'));
  let bridge;
  let mutating = false;
  let closing = false;
  let draining = false;
  const empty = () => ({ configured: false, config: {}, state: {}, logs: [], history: [] });
  let personnel;
  let personnelLocked = false;
  function snapshot() {
    if (!bridge) return empty();
    const current = bridge.snapshot();
    if (!personnel) return { ...current, configured: true };
    const profiles = current.config.scenicProfiles.filter(profile => profile.scenicIds.includes(personnel.scenicId));
    if (!profiles.some(profile => profile.id === current.config.activeScenicProfileId)) {
      return { ...empty(), state: { printBusy: current.state.printBusy, autoPrint: current.state.autoPrint } };
    }
    return { ...current, configured: true, config: { ...current.config, scenicProfiles: profiles } };
  }
  const emit = () => send({ event: 'snapshot', data: snapshot() });
  const credentials = new Map();
  const authorizedBase = process.env.PRINT_AGENT_BASE || DEFAULT_OPERATION_BASE;
  let initialized = false;
  const stored = () => fs.existsSync(configPath) ? JSON.parse(fs.readFileSync(configPath, 'utf8')) : {};
  const stripCredentials = ({ token, ...payload }) => ({
    ...payload,
    scenicProfiles: payload.scenicProfiles.map(({ token: secret, ...profile }) => profile),
  });
  const authorizedProfiles = raw => (raw.scenicProfiles || [])
    .filter(profile => credentials.has(profile.id))
    .map(profile => ({ ...profile, token: credentials.get(profile.id) }));
  function authorizeRequest(route, token) {
    if (!personnel || /^\/print-agents\/(?:crash-reports$|jobs\/[^/]+\/(?:result$|recover$|files\/))/.test(route)) return null;
    if (personnelLocked) throw new Error('工作台人员会话已锁定');
    const profile = bridge?.runtime.getConfig().scenicProfiles.find(entry => entry.token === token);
    if (profile && !profile.scenicIds.includes(personnel.scenicId)) throw new Error('打印档案不属于当前工作景区');
    return personnel.token;
  }
  async function boot() {
    bridge = await createRuntime({ configPath,
      lockDir: path.join(path.dirname(configPath), '.runtime'), skipLock: true,
      transformSavedConfig: stripCredentials,
      authorizeRequest: personnel ? authorizeRequest : undefined,
      canTakeWork: () => !personnelLocked && !closing && !draining,
      canPollPrinters: () => !personnelLocked && !closing && !mutating,
      printerDiagnostics: true,
      transformRaw(raw) {
        const profiles = authorizedProfiles(raw);
        const selected = personnel && profiles.find(profile => (profile.scenicIds || []).includes(personnel.scenicId));
        return { ...raw, base: authorizedBase, token: profiles[0].token, scenicProfiles: profiles,
          ...(selected ? { activeScenicProfileId: selected.id } : {}) };
      },
      forceManualStart: true, includePrintIssues: true, onStateChange: emit });
    if (!closing && !draining) bridge.start();
  }
  const read = readline.createInterface({ input, crlfDelay: Infinity });
  const mutations = new Set(['initialize', 'installPrintAuthorization', 'saveConfig', 'autoPrint', 'printJobs', 'continueJobs',
    'printPickupCardPdf', 'registerPickupCardPaper',
    'markUnprinted', 'confirmPrinted', 'recoverPrintJob', 'queryJobs', 'refreshJobs', 'retryGenerationImage',
    'trialPrintItem', 'downloadJobZip',
    'activateScenicProfile', 'deleteScenicProfile',
    'correctPhotoBatch', 'removeBatchPhoto', 'savePhotoBatchSplit', 'movePhotoBatchPhoto', 'removePhotoBatch']);
  function batchConfig(scope) {
    const config = bridge.runtime.getConfig();
    if (scope === undefined) return config;
    if (personnel && scope?.scenicId !== personnel.scenicId) throw new Error('机位不属于当前工作景区');
    const profile = config.scenicProfiles.find((entry) => entry.id === scope?.profileId);
    if (!profile || (scope.scenicId && !profile.scenicIds.includes(scope.scenicId))) {
      throw new Error('机位所属景区的打印档案已变更，请重新打开取片批次');
    }
    return { ...config, token: profile.token };
  }

  async function dispatch(method, args, requestId) {
    if (method === 'snapshot') return snapshot();
    if (method === 'listPrinters') return listPrinters({ includeDrivers: args[0] === true });
    if (method === 'listPrinterDrivers') {
      if (process.platform !== 'win32') throw new Error('当前平台不支持读取 Windows 打印驱动');
      return callWindowsPrinter(['drivers']);
    }
    if (method === 'checkPickupCardPaper') {
      if (process.platform !== 'win32') throw new Error('当前平台不支持读取 Windows 纸型');
      if (typeof args[0] !== 'string' || !args[0]) throw new Error('请选择取片卡打印机');
      return require('./pickup-card-print').checkPickupCardPaper(root, ...args);
    }
    if (method === 'initialize') {
      if (initialized) return snapshot();
      if (args[1]) {
        if (typeof args[1].token !== 'string' || !/^[1-9]\d*$/.test(args[1].scenicId)) {
          throw new Error('工作台人员会话或景区无效');
        }
        personnel = args[1];
      }
      for (const [id, token] of Object.entries(args[0] || {})) {
        if (/^[a-f0-9-]{36}$/.test(id) && /^[a-f0-9]{64}$/.test(token)) credentials.set(id, token);
      }
      if (authorizedProfiles(stored()).length) await boot();
      initialized = true;
      return snapshot();
    }
    if (method === 'lockPersonnel') {
      personnelLocked = true;
      bridge?.setPrinterStatusVisible(false);
      if (bridge) bridge.scheduler.stop();
      return { locked: true };
    }
    if (method === 'resumePersonnel') {
      personnelLocked = false;
      if (bridge) {
        bridge.scheduler.setAutoPrint(false);
        bridge.start();
      }
      return snapshot();
    }
    if (method === 'pauseForExit') {
      draining = true;
      bridge?.scheduler.setAutoPrint(false);
      bridge?.scheduler.stop();
      return snapshot();
    }
    if (method === 'resumeAfterExitPause') {
      draining = false;
      if (!personnelLocked) bridge?.start();
      return snapshot();
    }
    if (personnelLocked && method !== 'shutdown' && !(method === 'autoPrint' && args[0] === false)) {
      throw new Error('工作台人员会话已锁定');
    }
    if (method === 'registerPickupCardPaper') {
      if (!personnel) throw new Error('请先登录工作台');
      if (process.platform !== 'win32') throw new Error('当前平台不支持登记 Windows 纸型');
      const [printer, width, height] = args;
      if (typeof printer !== 'string' || !(await listPrinters()).includes(printer)) {
        throw new Error('所选打印机已移除，请刷新并重新选择');
      }
      return require('./pickup-card-print').registerPickupCardPaper(root, printer, width, height);
    }
    if (method === 'printPickupCardPdf') {
      if (!personnel) throw new Error('请先登录工作台');
      const [printer, file, width, height] = args;
      if (typeof printer !== 'string' || !(await listPrinters()).includes(printer)) {
        throw new Error('所选打印机已移除，请刷新并重新选择');
      }
      if (typeof file !== 'string' || !path.isAbsolute(file) || path.extname(file).toLowerCase() !== '.pdf') {
        throw new Error('缺少本次下载的取片卡 PDF');
      }
      return require('./pickup-card-print').printPickupCardPdf(root, printer, file, width, height);
    }
    if (method === 'printerStatus') {
      if (!bridge) throw new Error('请先连接景区');
      if (!bridge.runtime.getConfig().statusCommand) throw new Error('当前平台未配置打印机状态观察');
      const printer = String(args[0]);
      const status = await require('./printer-status').probePrinter(bridge.runtime.getConfig(), printer);
      if (process.platform !== 'win32') return status;
      return { ...status, capabilities: await callWindowsPrinter(['capabilities', printer]) };
    }
    if (method === 'printerPreferences') {
      const printer = String(args[0] || '');
      if (process.platform === 'darwin') {
        const urls = [
          'x-apple.systempreferences:com.apple.Print-Scan-Settings.extension',
          'x-apple.systempreferences:com.apple.preference.printfax',
        ];
        let lastError;
        for (const url of urls) {
          try {
            await execute('open', [url]);
            return { opened: true, printer };
          } catch (error) {
            lastError = error;
          }
        }
        const detail = lastError.stderr?.trim() || lastError.message;
        throw new Error(`无法打开系统打印机设置：${detail}`);
      }
      if (process.platform !== 'win32') throw new Error('请在系统打印设置中调整打印机偏好');
      if (!(await listPrinters()).includes(printer)) throw new Error('打印机未安装');
      const child = require('node:child_process').spawn('rundll32.exe',
        ['printui.dll,PrintUIEntry', '/e', '/n', printer], { windowsHide: false, stdio: 'ignore' });
      await new Promise((resolve, reject) => { child.once('spawn', resolve); child.once('error', reject); });
      return { opened: true };
    }
    if (method === 'shutdown') {
      read.close();
      return { stopped: true };
    }
    if (method === 'installPrintAuthorization') {
      if (!initialized) throw new Error('打印内核尚未初始化');
      const { id, token, scenicId } = args[0] || {};
      if (!/^[a-f0-9-]{36}$/.test(id) || !/^[a-f0-9]{64}$/.test(token)) {
        throw new Error('打印设备凭据无效');
      }
      if (personnel && scenicId !== personnel.scenicId) throw new Error('打印授权不属于当前工作景区');
      if (bridge) {
        const result = await bridge.addScenicProfile({ id, token, scenicId, activate: Boolean(personnel) });
        credentials.set(id, token);
        return result;
      }
      const defaults = JSON.parse(fs.readFileSync(path.join(root,
        process.platform === 'darwin' ? 'config.mac.example.json' : 'config.example.json'), 'utf8'));
      const me = await fetchMe({ base: authorizedBase, token, authorizeRequest: personnel ? authorizeRequest : undefined });
      if (!me?.scenicId || String(me.scenicId) !== scenicId) throw new Error('打印授权景区不一致');
      const profile = { id, token, scenicIds: [scenicId], scenicName: me.scenicName, scenicCode: me.scenicCode };
      const storedConfig = stored();
      const config = normalizeConfig({
        ...defaults, ...storedConfig, printer: storedConfig.printer,
        ...profile, base: authorizedBase, scenicProfiles: [profile],
        activeScenicProfileId: id, autoPrint: false,
        lockDir: path.join(path.dirname(configPath), '.runtime'),
      }, { configPath, scriptDir: path.join(root, 'scripts') });
      credentials.set(id, token);
      saveConfig(config, configPath, stripCredentials);
      await boot();
      return snapshot();
    }
    if (!bridge) throw new Error('请先申请打印权限');
    if (personnel && !snapshot().configured && method !== 'sendCrashReport') {
      throw new Error('当前工作景区尚未开通打印');
    }
    if (method === 'setPrinterStatusVisible') {
      bridge.setPrinterStatusVisible(args[0] === true);
      return null;
    }
    if (method === 'refreshPrinterStatus') return bridge.refreshPrinterStatus(args[0]);
    if (method === 'readPrinterDiagnostics') return bridge.readPrinterDiagnostics();
    if (method === 'trialPrintItem') {
      try {
        return await bridge.trialPrintItem(...args);
      } catch (error) {
        if (!error.offlinePrinter) throw error;
        return { offlinePrinter: error.offlinePrinter, message: error.message };
      }
    }
    if (method === 'recoveryDetails') return bridge.scheduler.recoveryDetails(args[0]);
    if (method === 'recoverPrintJob') {
      await bridge.scheduler.recoverPrintJob(args[0], args[1], args[2]);
      return snapshot();
    }
    if (method === 'sendCrashReport') return sendCrashReport(batchConfig(), args[0]);
    if (method === 'listBatchStations') return listBatchStations(batchConfig(args[0]));
    if (method === 'listPhotoBatches') return listPhotoBatches(batchConfig(args[1]), args[0]);
    if (method === 'correctPhotoBatch') return correctPhotoBatch(batchConfig(args[2]), args[0], args[1]);
    if (method === 'previewPhotoBatchSplit') return previewPhotoBatchSplit(batchConfig(args[1]), args[0]);
    if (method === 'savePhotoBatchSplit') return savePhotoBatchSplit(batchConfig(args[2]), args[0], args[1]);
    if (method === 'movePhotoBatchPhoto') return movePhotoBatchPhoto(batchConfig(args[2]), args[0], args[1]);
    if (method === 'removeBatchPhoto') return removeBatchPhoto(batchConfig(args[3]), args[0], args[1], args[2]);
    if (method === 'removePhotoBatch') return removePhotoBatch(batchConfig(args[2]), args[0], args[1]);
    if (method === 'getBatchPhotoCapture') return getBatchPhotoCapture(batchConfig(args[2]), args[0], args[1]);
    if (method === 'saveConfig') {
      const { printer, printDpi, highPrintQuality, photoPrinters } = args[0] || {};
      if (photoPrinters !== undefined) {
        if (!Array.isArray(photoPrinters)) throw new Error('照片打印机配置必须是列表');
        const config = bridge.runtime.getConfig();
        const current = new Set([config.printer, ...(config.photoPrinters || []).map(device => device.printer)]);
        const available = new Set(await listPrinters());
        if (photoPrinters.some(device => !available.has(device?.printer) && !current.has(device?.printer))) {
          throw new Error('所选照片打印机已移除，请刷新并重新选择');
        }
      }
      await bridge.applyConfigPatch({
        ...(printer === undefined ? {} : { printer }),
        ...(printDpi === undefined ? {} : { printDpi }),
        ...(highPrintQuality === undefined ? {} : { highPrintQuality }),
        ...(photoPrinters === undefined ? {} : { photoPrinters }),
      });
      return snapshot();
    }
    if (method === 'activateScenicProfile') return bridge.activateScenicProfile(args[0] || {});
    if (method === 'deleteScenicProfile') return bridge.deleteScenicProfile(args[0] || {});
    if (method === 'autoPrint') {
      const enabled = Boolean(args[0]);
      if (!enabled && bridge.scheduler.getState().printBusy) {
        bridge.scheduler.setAutoPrint(false);
        return snapshot();
      }
      return bridge.setAutoPrint(enabled);
    }
    if (method === 'downloadJobZip') {
      return bridge.downloadJobZip(args[0], args[1], data =>
        send({ event: 'zipProgress', id: requestId, data }));
    }
    const methods = new Set(['printJobs', 'continueJobs', 'markUnprinted', 'confirmPrinted', 'queryJobs',
      'refreshJobs', 'retryGenerationImage', 'checkGenerationImage', 'latestGenerationCheck', 'previewJob', 'previewJobImage']);
    if (!methods.has(method)) throw new Error('不支持的操作');
    return bridge[method](...args);
  }
  read.on('line', async (line) => {
    let request;
    let ownsMutation = false;
    try {
      request = JSON.parse(line);
      if (!Number.isSafeInteger(request.id) || typeof request.method !== 'string'
          || !Array.isArray(request.args)) throw new Error('请求格式无效');
      if (closing) throw new Error('代理正在退出');
      const stop = request.method === 'autoPrint' && request.args[0] === false;
      const mutation = !stop && (mutations.has(request.method) || request.method === 'shutdown');
      if (draining && mutation && request.method !== 'shutdown') {
        throw new Error('工作台正在退出，已停止接受新任务');
      }
      const state = bridge?.scheduler.getState();
      const canRecover = request.method === 'recoverPrintJob' && !state?.manualPrintBusy;
      if (mutation && (mutating || (state?.printBusy && !canRecover))) {
        throw new Error('任务处理中，请等待完成；不能中断或重复送打');
      }
      if (mutation) { mutating = true; ownsMutation = true; }
      const data = await dispatch(request.method, request.args, request.id);
      send({ id: request.id, data });
    } catch (error) {
      send({ id: request?.id ?? null, error: error.message,
        ...(request?.method === 'correctPhotoBatch' && Number.isInteger(error.resultCode)
          ? { resultCode: error.resultCode } : {}) });
    } finally {
      if (ownsMutation) mutating = false;
    }
  });
  // Windows 上的 Node 启动器可能继续持有管道，因此也检查 Flutter 本身。
  const ownerCheck = workstationPid && setInterval(() => {
    if (isPidAlive(workstationPid)) return;
    read.close();
    input.destroy();
  }, 500).unref();
  read.once('close', () => {
    closing = true;
    clearInterval(ownerCheck);
    // 停止接新单；已送打任务完成回写后才释放锁。
    bridge?.setPrinterStatusVisible(false);
    if (bridge) bridge.scheduler.stop();
    const finish = () => {
      if (mutating || bridge?.scheduler.getState().printBusy || bridge?.scheduler.recovering) {
        return setTimeout(finish, 250);
      }
      if (bridge) bridge.stop();
      lock.release();
    };
    finish();
  });
  emit();
  return { snapshot };
}

if (require.main === module) {
  let outputClosed = false;
  // Flutter 意外退出会关闭 stdout。EPIPE 不能终止正在执行的送打/回写。
  process.stdout.on('error', (error) => {
    if (error.code === 'EPIPE' || error.code === 'ERR_STREAM_DESTROYED') outputClosed = true;
    else { process.stderr.write(`${error.message}\n`); process.exitCode = 1; }
  });
  const owner = Number(process.env.LVPAI_WORKSTATION_PID);
  const workstationPid = Number.isInteger(owner) && owner > 0 && owner <= 0x7fffffff ? owner : undefined;
  serve({ configPath: process.env.PRINT_AGENT_CONFIG, root: path.resolve(__dirname, '..'), workstationPid,
    send: (message) => { if (!outputClosed) process.stdout.write(`${JSON.stringify(message)}\n`); } })
    .catch((error) => {
      if (error.code === 'ELOCKED') {
        process.stdout.write(`${JSON.stringify({ event: 'startupError', code: error.code })}\n`);
      } else {
        process.stderr.write(`${error.message}\n`);
      }
      process.exitCode = 1;
    });
}
module.exports = { serve, listPrinters };
