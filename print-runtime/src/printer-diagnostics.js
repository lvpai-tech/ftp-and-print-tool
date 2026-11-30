'use strict';

const fs = require('node:fs');
const path = require('node:path');

const MAX_BYTES = 5 * 1024 * 1024;
const SEGMENT_BYTES = 256 * 1024;
const RETENTION_MS = 7 * 24 * 60 * 60 * 1000;
const FILE_NAME = /^\d{4}-\d{2}-\d{2}-\d{16}\.ndjson$/;
const fields = ['printer', 'action', 'status', 'reasonCode', 'reportedFlags', 'adapter', 'driver', 'portType', 'version'];

function sanitize(event) {
  const clean = Object.fromEntries(fields.map(key => [
    key,
    typeof event[key] === 'string' ? event[key].replace(/[\x00-\x1f\x7f]/g, ' ').slice(0, 160) : '',
  ]));
  if (Number.isSafeInteger(event.elapsedMs) && event.elapsedMs >= 0) clean.elapsedMs = event.elapsedMs;
  return clean;
}

function formatPrinterDiagnostic(input) {
  const event = sanitize(input);
  const context = [event.adapter, event.driver, event.portType, event.version && `版本 ${event.version}`].filter(Boolean);
  return `打印机「${event.printer}」${event.action}：${event.status}`
    + (event.reasonCode ? `（${event.reasonCode}）` : '')
    + (event.reportedFlags ? `，队列读数 ${event.reportedFlags}` : '')
    + (Number.isSafeInteger(event.elapsedMs) ? `，查询耗时 ${event.elapsedMs} ms` : '')
    + (context.length ? ` · ${context.join(' · ')}` : '');
}

function createPrinterDiagnostics(lockDir, now = Date.now) {
  const directory = path.join(lockDir, 'printer-diagnostics');

  function segments() {
    if (!fs.existsSync(directory)) return [];
    const files = fs.readdirSync(directory, { withFileTypes: true })
      .filter(entry => entry.isFile() && FILE_NAME.test(entry.name))
      .map(entry => entry.name).sort();
    const cutoff = new Date(now() - RETENTION_MS).toISOString().slice(0, 10);
    const recent = [];
    for (const name of files) {
      const file = path.join(directory, name);
      if (name.slice(0, 10) < cutoff) fs.unlinkSync(file);
      else recent.push({ name, file, size: fs.statSync(file).size });
    }
    return recent;
  }

  function prune(files, incomingSize = 0) {
    let total = files.reduce((sum, file) => sum + file.size, incomingSize);
    while (total > MAX_BYTES && files.length) {
      const oldest = files.shift();
      fs.unlinkSync(oldest.file);
      total -= oldest.size;
    }
    return files;
  }

  function append(event) {
    const at = new Date(now()).toISOString();
    const entry = { at, ...sanitize(event) };
    // A leading newline isolates the next entry from a partial tail left by an interrupted write.
    const line = `\n${JSON.stringify(entry)}\n`;
    fs.mkdirSync(directory, { recursive: true });
    const files = prune(segments(), Buffer.byteLength(line));
    const day = at.slice(0, 10);
    const latest = files.at(-1);
    if (latest?.name.startsWith(day) && latest.size + Buffer.byteLength(line) <= SEGMENT_BYTES) {
      fs.appendFileSync(latest.file, line);
    } else {
      const ordinal = latest ? Number(latest.name.slice(11, 27)) + 1 : 0;
      const name = `${day}-${String(ordinal).padStart(16, '0')}.ndjson`;
      fs.appendFileSync(path.join(directory, name), line);
    }
    return entry;
  }

  function recent(limit = 100) {
    const events = [];
    const cutoff = now() - RETENTION_MS;
    for (const { file } of prune(segments()).reverse()) {
      for (const line of fs.readFileSync(file, 'utf8').split('\n').reverse()) {
        if (!line || line.length > 4096) continue;
        let value;
        try { value = JSON.parse(line); } catch { continue; }
        if (typeof value?.at !== 'string' || !(Date.parse(value.at) >= cutoff)) continue;
        events.push({ at: value.at, ...sanitize(value) });
        if (events.length === limit) return events.reverse();
      }
    }
    return events.reverse();
  }

  return { append, recent };
}

module.exports = { createPrinterDiagnostics, formatPrinterDiagnostic };
