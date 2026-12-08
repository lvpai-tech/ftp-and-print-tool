"""Exercise the built Win32 photo DLL with synthetic 4 × 6 test charts."""

import argparse
import ctypes as ct
from ctypes import wintypes as wt
import json
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import time
import zlib


def native_print(library, *arguments):
    argv = (ct.c_wchar_p * len(arguments))(*arguments)
    status = ct.c_int()
    result = library.LvpaiPrint(len(argv), argv, ct.byref(status))
    if not result:
        raise RuntimeError('Print library did not return a result')
    try:
        response = ct.string_at(result).decode('utf-8')
        if status.value:
            raise RuntimeError(f'{arguments[0]} status {status.value}: {response}')
        return json.loads(response)
    finally:
        library.LvpaiFreePrintResult(result)


def write_chart(path, width, height):
    def block(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            edge = min(x, y, width - x - 1, height - y - 1)
            if edge < 3:
                rgb = (0, 0, 0)
            elif edge < 12:
                rgb = (255, 255, 255)
            elif y < height // 2:
                rgb = (x * 255 // width, y * 510 // height, 90)
            else:
                gray = 32 * min(7, x * 8 // width)
                rgb = (gray,) * 3
            rows.extend(rgb)
    path.write_bytes(
        b'\x89PNG\r\n\x1a\n'
        + block(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
        + block(b'IDAT', zlib.compress(rows))
        + block(b'IEND', b'')
    )


class JobInfo(ct.Structure):
    _fields_ = [
        ('id', wt.DWORD),
        *[(field, ct.c_void_p) for field in (
            'printer', 'machine', 'user', 'document', 'notify', 'datatype',
            'processor', 'parameters', 'driver', 'devmode', 'textStatus', 'security',
        )],
        *[(field, wt.DWORD) for field in (
            'status', 'priority', 'position', 'start', 'until', 'totalPages', 'size',
        )],
        ('submitted', wt.WORD * 8),
        ('time', wt.DWORD),
        ('pagesPrinted', wt.DWORD),
    ]


def observe_job(queue, job_id):
    spooler = ct.WinDLL('winspool.drv', use_last_error=True)
    spooler.OpenPrinterW.argtypes = [wt.LPCWSTR, ct.POINTER(wt.HANDLE), ct.c_void_p]
    spooler.GetJobW.argtypes = [wt.HANDLE, wt.DWORD, wt.DWORD, ct.c_void_p, wt.DWORD, ct.POINTER(wt.DWORD)]
    spooler.ClosePrinter.argtypes = [wt.HANDLE]
    handle = wt.HANDLE()
    if not spooler.OpenPrinterW(queue, ct.byref(handle), None):
        raise ct.WinError(ct.get_last_error())
    last = None
    readback = []
    try:
        for _ in range(25):
            needed = wt.DWORD()
            spooler.GetJobW(handle, job_id, 2, None, 0, ct.byref(needed))
            if not needed.value:
                readback.append({'noLongerVisible': True, 'win32Error': ct.get_last_error()})
                break
            buf = ct.create_string_buffer(needed.value)
            if not spooler.GetJobW(handle, job_id, 2, buf, len(buf), ct.byref(needed)):
                continue
            info = JobInfo.from_buffer(buf)
            current = {'status': info.status, 'pagesPrinted': info.pagesPrinted}
            if info.devmode and ct.c_ushort.from_address(info.devmode + 68).value >= 220:
                mode = ct.string_at(info.devmode, 220)
                current['paper'] = struct.unpack_from('<h', mode, 78)[0]
                current['dpiX'] = struct.unpack_from('<h', mode, 90)[0]
                current['dpiY'] = struct.unpack_from('<h', mode, 96)[0]
                current['media'] = struct.unpack_from('<I', mode, 196)[0]
            if current != last:
                readback.append(current)
                print(json.dumps({'spooler': current}), flush=True)
                last = current
            time.sleep(1)
    finally:
        spooler.ClosePrinter(handle)
    return readback


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('queue')
    parser.add_argument('--dll', type=Path, default=Path('build/windows/x64/runner/Release/lvpai_print_win32.dll'))
    parser.add_argument('--media', default='')
    parser.add_argument('--quality', default='')
    parser.add_argument('--resolution', default='')
    parser.add_argument('--print', action='store_true', help='Send one synthetic portrait test chart')
    args = parser.parse_args()

    library = ct.WinDLL(str(args.dll.resolve()))
    library.LvpaiPrint.argtypes = [ct.c_int, ct.POINTER(ct.c_wchar_p), ct.POINTER(ct.c_int)]
    library.LvpaiPrint.restype = ct.c_void_p
    library.LvpaiFreePrintResult.argtypes = [ct.c_void_p]
    library.LvpaiFreePrintResult.restype = None
    options = [args.media, args.quality, args.resolution]
    capabilities = native_print(library, 'photo-settings', args.queue, '0', *options)
    print(json.dumps({'queue': args.queue, 'capabilities': capabilities}, ensure_ascii=False), flush=True)
    validate = native_print(library, 'photo-validate', args.queue, '0', *options)
    print(json.dumps({'validated': validate}), flush=True)
    with TemporaryDirectory(prefix='lvpai-win-photo-smoke-') as directory:
        portrait = Path(directory, 'portrait.png')
        landscape = Path(directory, 'landscape.png')
        for file, width, height in [(portrait, 400, 600), (landscape, 600, 400)]:
            write_chart(file, width, height)
            result = native_print(library, 'layout', args.queue, str(file), 'Lvpai 4x6 test chart', '1', '0', *options)
            print(json.dumps({'layout': result}), flush=True)
        if args.print:
            result = native_print(library, 'print', args.queue, str(portrait), 'Lvpai 4x6 test chart', '1', '0', *options)
            print(json.dumps({'submitted': result}), flush=True)
            print(json.dumps({'jobReadback': observe_job(args.queue, result['jobId'])}), flush=True)


if __name__ == '__main__':
    main()
