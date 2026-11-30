'use strict';

const { describePrinter, probePrinter, reportedPrinterFlags } = require('./printer-status');

const REFRESH_MS = 5000;
const BACKGROUND_REFRESH_MS = 15000;
const STALE_MS = 15000;

function createPrinterMonitor({ getConfig, canPoll, onChange, onRecovery, report }) {
  const readings = new Map();
  const pending = new Map();
  const recoveryPending = new Set();
  let timer;
  let visible = false;
  let autoPolling = false;

  function queues(config) {
    if (!config.statusCommand || config.skipPrint) return [];
    return config.photoPrinters ?? (config.printer ? [{ printer: config.printer, autoPrint: true }] : []);
  }

  function snapshot() {
    const config = getConfig();
    return queues(config).map(({ printer, location }) => {
      const reading = readings.get(printer)?.summary;
      const fresh = reading && Date.now() - reading.checkedAt <= STALE_MS;
      return {
        printer,
        profileId: config.activeScenicProfileId,
        location: location || '',
        ...reading,
        status: fresh ? reading.status : 'pending',
        reasonCode: fresh ? reading.reasonCode : reading ? 'Stale' : null,
        reason: fresh ? reading.reason : reading ? '上次读数已过期' : '',
      };
    });
  }

  function observe(printer, raw, readingId, elapsedMs) {
    if (!queues(getConfig()).some(queue => queue.printer === printer)) return;
    const previous = readings.get(printer);
    if (previous && previous.id > readingId) return;
    const state = describePrinter(raw);
    const checkedAt = Date.now();
    const summary = {
      ...state,
      checkedAt,
      elapsedMs,
      reportedFlags: reportedPrinterFlags(raw),
      driver: raw?.driver ?? previous?.summary.driver,
      portType: raw?.portType ?? previous?.summary.portType,
      lastReadAt: raw ? checkedAt : previous?.summary.lastReadAt ?? null,
    };
    readings.set(printer, { id: readingId, summary });
    if (state.status === 'offline' || state.status === 'fault') recoveryPending.add(printer);
    if (previous?.summary.status !== state.status || previous?.summary.reason !== state.reason) {
      report('状态变化', printer, summary);
    }
    onChange();
  }

  async function refresh(printer) {
    const config = getConfig();
    if (!queues(config).some(queue => queue.printer === printer)) {
      throw new Error('当前打印档案未配置该队列的状态检查');
    }
    let request = pending.get(printer);
    if (request?.config !== config) {
      const read = probePrinter(config, printer).catch(() => {});
      request = { config, read };
      pending.set(printer, request);
      read.finally(() => {
        if (pending.get(printer) === request) pending.delete(printer);
      });
    }
    await request.read;
    if (config !== getConfig()) throw new Error('打印设置已变更，请重新检测');
    return snapshot().find(queue => queue.printer === printer);
  }

  function tick() {
    const config = getConfig();
    const printers = queues(config);
    if (!printers.length) return;
    onChange();
    for (const { printer, autoPrint } of printers) {
      if ((!visible && !autoPrint) || !canPoll(printer) || pending.has(printer)) continue;
      refresh(printer).then(reading => {
        if (getConfig() !== config || !canPoll(printer)) return;
        if (reading.status === 'ready' && recoveryPending.delete(printer)
            && autoPolling && autoPrint && onRecovery(printer)) {
          report('恢复派单检查', printer, reading);
          onChange();
        }
      }).catch(() => {});
    }
  }

  function reschedule() {
    clearInterval(timer);
    timer = undefined;
    if (!visible && !autoPolling) return;
    timer = setInterval(tick, visible ? REFRESH_MS : BACKGROUND_REFRESH_MS);
    timer.unref();
    tick();
  }

  function setVisible(next) {
    if (visible === next) return;
    visible = next;
    reschedule();
  }

  function setAutoPolling(next) {
    if (autoPolling === next) return;
    autoPolling = next;
    if (!visible) reschedule();
  }

  function reset() {
    readings.clear();
    pending.clear();
    recoveryPending.clear();
    queueMicrotask(() => { if (timer) tick(); });
  }

  async function recheck(printer) {
    const reading = await refresh(printer);
    report('手动检测', printer, reading);
    onChange();
    return reading;
  }

  return { observe, snapshot, recheck, setVisible, setAutoPolling, reset };
}

module.exports = { createPrinterMonitor };
