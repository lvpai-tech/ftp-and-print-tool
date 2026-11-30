'use strict';

const path = require('node:path');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { appRoot } = require('./paths');

const execute = promisify(execFile);
const WINDOWS_PRINT_COMMAND = [
  '{winPrint}', 'print', '{printer}', '{file}', '{documentName}', '{copies}', '{dpi}', '{highQuality}',
];
const WINDOWS_STATUS_COMMAND = ['{winPrint}', 'status', '{printer}'];
const LEGACY_PRINT_COMMAND = [
  '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', '{scriptDir}/print-image.ps1',
  '-File', '{file}', '-Printer', '{printer}', '-Copies', '{copies}', '-Kind', '{kind}',
];
const LEGACY_STATUS_COMMAND = [
  '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', '{scriptDir}/printer-status.ps1', '-Printer', '{printer}',
];

function isLegacyWindowsCommand(command, template) {
  return Array.isArray(command) && /^powershell(?:\.exe)?$/i.test(command[0])
    && command.length === template.length + 1 && template.every((part, index) => part === command[index + 1]);
}

function usesWindowsPrintHelper(command) {
  return command[0] === '{winPrint}' && command[1] === 'print';
}

function windowsPrintHelper() {
  return process.env.LVPAI_WIN_PRINT_HELPER || path.join(appRoot(), '..', 'lvpai_print_win32.exe');
}

async function callWindowsPrinter(args) {
  const { stdout } = await execute(windowsPrintHelper(), args, {
    windowsHide: true, encoding: 'utf8', timeout: 20000,
  });
  return JSON.parse(stdout);
}

module.exports = {
  WINDOWS_PRINT_COMMAND, WINDOWS_STATUS_COMMAND, LEGACY_PRINT_COMMAND, LEGACY_STATUS_COMMAND,
  isLegacyWindowsCommand, usesWindowsPrintHelper, windowsPrintHelper, callWindowsPrinter,
};
