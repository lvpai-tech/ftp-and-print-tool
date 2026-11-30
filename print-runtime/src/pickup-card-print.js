'use strict';

const { execFile } = require('node:child_process');
const { open } = require('node:fs/promises');
const path = require('node:path');
const { promisify } = require('node:util');
const { CUPS_SOCKET, parseCupsJobId } = require('./mac-printer');

const execute = promisify(execFile);
const unknown = '送打结果无法确认，请核对系统队列和已出卡片后再决定是否补打';

function pickupPaper(width, height) {
  if (width === undefined && height === undefined) return { width: 54, height: 90, label: '54 × 90 mm' };
  if (!Number.isFinite(width) || !Number.isFinite(height) || width < 30 || width > 300 || height < 30 || height > 400) {
    throw new Error('取片卡纸张尺寸无效');
  }
  return { width, height, label: `${width} × ${height} mm` };
}

function runWindowsPickup(root, printer, paper, { file, register = false } = {}) {
  return execute('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
    path.join(root, 'scripts', 'print-pickup-card.ps1'), ...(file ? [] : [register ? '-RegisterPaper' : '-CheckPaper'])], {
    env: { ...process.env, LVPAI_PICKUP_PRINTER: printer, LVPAI_PICKUP_PDF: file ?? '',
      LVPAI_PICKUP_WIDTH_MM: String(paper.width), LVPAI_PICKUP_HEIGHT_MM: String(paper.height) },
    windowsHide: true, timeout: file ? 15 * 60_000 : 20_000,
  });
}

async function registerPickupCardPaper(root, printer, width, height) {
  const paper = pickupPaper(width, height);
  try {
    const { stdout } = await runWindowsPickup(root, printer, paper, { register: true });
    const status = stdout.trim();
    if (['listed', 'registered', 'custom'].includes(status)) return status;
  } catch (error) {
    if (error.code === 21) return 'unsupported';
  }
  throw new Error('无法配置所选打印机的纸型，请检查系统队列后重试');
}

async function checkPickupCardPaper(root, printer, width, height) {
  const paper = pickupPaper(width, height);
  try {
    await runWindowsPickup(root, printer, paper);
    return true;
  } catch (error) {
    if (error.code === 21) return false;
    throw new Error('无法读取所选打印机的纸型，请检查系统队列后刷新');
  }
}

async function printPickupCardPdf(root, printer, file, width, height) {
  const paper = pickupPaper(width, height);
  const source = await open(file);
  try {
    const header = Buffer.alloc(5);
    await source.read(header);
    if (header.toString('ascii') !== '%PDF-') throw new Error('取片卡文件不是有效的 PDF');
  } finally {
    await source.close();
  }
  if (process.platform === 'win32') {
    try {
      await runWindowsPickup(root, printer, paper, { file });
      return { submitted: true };
    } catch (error) {
      if (error.code === 21) throw new Error(`所选打印机未提供 ${paper.label} 纸型，请在驱动中添加卡纸规格后重试`);
      if (error.code === 22) throw new Error(`无法读取取片卡 PDF，或页面尺寸不是 ${paper.label}`);
      throw new Error(unknown);
    }
  }
  if (process.platform === 'darwin') {
    const options = { env: { ...process.env, CUPS_SERVER: CUPS_SOCKET, LC_ALL: 'C' }, timeout: 30_000 };
    const { stdout: capabilities } = await execute('/usr/bin/lpoptions', ['-p', printer, '-l'], options);
    const sizes = capabilities.split('\n').find((line) => line.startsWith('PageSize/'))
      ?.split(': ').at(1)?.trim().split(/\s+/).map((value) => value.replace(/^\*/, '')) ?? [];
    const media = sizes.find((size) => {
      const match = /(?:^|_)(\d+(?:\.\d+)?)x(\d+(?:\.\d+)?)(mm)?$/i.exec(size);
      return match && Math.abs(Number(match[1]) - paper.width) < 0.1 &&
        Math.abs(Number(match[2]) - paper.height) < 0.1;
    }) ?? (sizes.includes('Custom') ? `Custom.${paper.width}x${paper.height}mm` : null);
    if (!media) throw new Error(`所选打印机未提供 ${paper.label} 或自定义纸型，请检查系统打印机配置`);
    try {
      const { stdout } = await execute('/usr/bin/lp', ['-d', printer, '-n', '1',
        '-t', path.basename(file), '-o', `media=${media}`, '-o', 'sides=one-sided',
        '-o', 'print-scaling=none', '-o', 'ipp-attribute-fidelity=true', '--', file], options);
      const jobId = parseCupsJobId(stdout, printer);
      if (jobId == null) throw new Error(unknown);
      return { submitted: true, jobId: `${printer}-${jobId}` };
    } catch (_) {
      throw new Error(unknown);
    }
  }
  throw new Error('当前平台仅支持下载取片卡文件');
}

module.exports = { checkPickupCardPaper, registerPickupCardPaper, printPickupCardPdf };
