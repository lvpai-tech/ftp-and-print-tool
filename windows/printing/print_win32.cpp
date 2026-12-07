#include <windows.h>
#include <winspool.h>
#include <gdiplus.h>
#include <shlwapi.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Streams.h>

#include <algorithm>
#include <cstddef>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <sstream>
#include <limits>
#include <memory>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

namespace {

std::string Utf8(const wchar_t* value) {
  if (!value || !*value) return {};
  const int length = WideCharToMultiByte(CP_UTF8, 0, value, -1, nullptr, 0, nullptr, nullptr);
  if (length <= 0) throw std::runtime_error("Could not encode UTF-8");
  std::string result(static_cast<size_t>(length), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value, -1, result.data(), length, nullptr, nullptr);
  result.pop_back();
  return result;
}

std::string Json(const wchar_t* value) {
  std::string result = "\"";
  for (unsigned char ch : Utf8(value)) {
    if (ch == '\\' || ch == '"') result += '\\';
    if (ch < 32) {
      char escaped[7];
      std::snprintf(escaped, sizeof(escaped), "\\u%04x", static_cast<unsigned int>(ch));
      result += escaped;
    } else {
      result += static_cast<char>(ch);
    }
  }
  return result + '"';
}

[[noreturn]] void WinError(const char* operation) {
  const DWORD error = GetLastError();
  throw std::runtime_error(std::string(operation) + " (Win32 " + std::to_string(error) + ")");
}

// The required size can change between Winspool calls as the queue changes.
template <typename Read>
std::vector<BYTE> ReadSpooler(const char* operation, Read read) {
  std::vector<BYTE> buffer;
  for (int attempt = 0; attempt < 4; ++attempt) {
    DWORD needed = 0;
    if (read(buffer.empty() ? nullptr : buffer.data(), static_cast<DWORD>(buffer.size()), &needed)) {
      return buffer;
    }
    if (GetLastError() != ERROR_INSUFFICIENT_BUFFER || needed <= buffer.size()) WinError(operation);
    buffer.resize(needed);
  }
  throw std::runtime_error(std::string(operation) + ": print queue changed during query");
}

struct CloseQueue {
  void operator()(HANDLE handle) const { ClosePrinter(handle); }
};
using Queue = std::unique_ptr<void, CloseQueue>;

Queue OpenQueue(const wchar_t* name) {
  HANDLE handle = nullptr;
  if (!OpenPrinterW(const_cast<wchar_t*>(name), &handle, nullptr)) WinError("OpenPrinterW");
  return Queue(handle);
}

std::vector<BYTE> QueueInfo(HANDLE printer) {
  return ReadSpooler("GetPrinterW", [=](BYTE* data, DWORD size, DWORD* needed) {
    return GetPrinterW(printer, 2, data, size, needed);
  });
}

void ListPrinters(std::ostream& output) {
  DWORD count = 0;
  const auto buffer = ReadSpooler("EnumPrintersW", [&](BYTE* data, DWORD size, DWORD* needed) {
    return EnumPrintersW(PRINTER_ENUM_LOCAL | PRINTER_ENUM_CONNECTIONS, nullptr, 2,
                         data, size, needed, &count);
  });
  const auto* printers = reinterpret_cast<const PRINTER_INFO_2W*>(buffer.data());
  output << '[';
  for (DWORD i = 0; i < count; ++i) {
    if (i) output << ',';
    output << "{\"Name\":" << Json(printers[i].pPrinterName)
              << ",\"DriverName\":" << Json(printers[i].pDriverName) << '}';
  }
  output << "]\n";
}

void ListPrinterDrivers(std::ostream& output) {
  DWORD count = 0;
  const auto buffer = ReadSpooler("EnumPrinterDriversW", [&](BYTE* data, DWORD size, DWORD* needed) {
    return EnumPrinterDriversW(nullptr, nullptr, 1, data, size, needed, &count);
  });
  const auto* drivers = reinterpret_cast<const DRIVER_INFO_1W*>(buffer.data());
  output << '[';
  for (DWORD i = 0; i < count; ++i) {
    if (i) output << ',';
    output << Json(drivers[i].pName);
  }
  output << "]\n";
}

std::wstring Flags(DWORD value, std::initializer_list<std::pair<DWORD, const wchar_t*>> names) {
  std::wstring result;
  for (const auto& [flag, name] : names) {
    if ((value & flag) == 0) continue;
    if (!result.empty()) result += L", ";
    result += name;
  }
  return result;
}

std::wstring PrinterFlags(const PRINTER_INFO_2W& info) {
  DWORD status = info.Status;
  if (info.Attributes & PRINTER_ATTRIBUTE_WORK_OFFLINE) status |= PRINTER_STATUS_OFFLINE;
  return Flags(status, {
      {PRINTER_STATUS_PAPER_OUT, L"PaperOut"}, {PRINTER_STATUS_PAPER_JAM, L"PaperJam"},
      {PRINTER_STATUS_PAPER_PROBLEM, L"PaperProblem"}, {PRINTER_STATUS_MANUAL_FEED, L"ManualFeed"},
      {PRINTER_STATUS_OFFLINE, L"Offline"}, {PRINTER_STATUS_ERROR, L"Error"},
      {PRINTER_STATUS_PAUSED, L"Paused"}, {PRINTER_STATUS_DOOR_OPEN, L"DoorOpen"},
      {PRINTER_STATUS_NO_TONER, L"NoToner"}, {PRINTER_STATUS_OUTPUT_BIN_FULL, L"OutputBinFull"},
      {PRINTER_STATUS_NOT_AVAILABLE, L"NotAvailable"}, {PRINTER_STATUS_USER_INTERVENTION, L"UserIntervention"},
      {PRINTER_STATUS_OUT_OF_MEMORY, L"OutOfMemory"}, {PRINTER_STATUS_SERVER_UNKNOWN, L"ServerUnknown"},
      {PRINTER_STATUS_PENDING_DELETION, L"NotAvailable"},
      {PRINTER_STATUS_PRINTING, L"Printing"}, {PRINTER_STATUS_BUSY, L"Busy"},
      {PRINTER_STATUS_PROCESSING, L"Processing"}, {PRINTER_STATUS_IO_ACTIVE, L"IOActive"},
      {PRINTER_STATUS_WARMING_UP, L"WarmingUp"}, {PRINTER_STATUS_INITIALIZING, L"Initializing"},
      {PRINTER_STATUS_WAITING, L"Waiting"},
  });
}

void PrinterStatus(std::ostream& output, const wchar_t* name) {
  const auto queue = OpenQueue(name);
  const auto info = QueueInfo(queue.get());
  const auto& printer = *reinterpret_cast<const PRINTER_INFO_2W*>(info.data());
  DWORD count = 0;
  const auto jobs = ReadSpooler("EnumJobsW", [&](BYTE* data, DWORD size, DWORD* needed) {
    return EnumJobsW(queue.get(), 0, MAXDWORD, 1, data, size, needed, &count);
  });
  const auto* entries = reinterpret_cast<const JOB_INFO_1W*>(jobs.data());
  const auto status = PrinterFlags(printer);
  const std::wstring portName = printer.pPortName ? printer.pPortName : L"";
  const wchar_t* portType = portName.rfind(L"WSD-", 0) == 0 ? L"WSD"
      : portName.rfind(L"USB", 0) == 0 ? L"USB"
      : portName.rfind(L"IP_", 0) == 0 ? L"TCP/IP" : L"";
  output << "{\"printer\":" << Json(printer.pPrinterName)
            << ",\"driver\":" << Json(printer.pDriverName)
            << ",\"portType\":" << Json(portType)
            << ",\"printerStatus\":" << Json(status.empty() ? L"Normal" : status.c_str()) << ",\"jobs\":[";
  for (DWORD i = 0; i < count; ++i) {
    const auto& job = entries[i];
    const auto flags = Flags(job.Status, {
        {JOB_STATUS_PRINTED, L"Printed"}, {JOB_STATUS_COMPLETE, L"Transferred"},
        {JOB_STATUS_SPOOLING, L"Spooling"}, {JOB_STATUS_PRINTING, L"Printing"},
        {JOB_STATUS_PAUSED, L"Paused"}, {JOB_STATUS_ERROR, L"Error"},
        {JOB_STATUS_OFFLINE, L"Offline"}, {JOB_STATUS_PAPEROUT, L"PaperOut"},
        {JOB_STATUS_BLOCKED_DEVQ, L"Blocked"}, {JOB_STATUS_USER_INTERVENTION, L"UserIntervention"},
        {JOB_STATUS_DELETING, L"Deleting"}, {JOB_STATUS_DELETED, L"Deleted"},
    });
    const auto& time = job.Submitted;
    char timestamp[32];
    std::snprintf(timestamp, sizeof(timestamp), "%04u-%02u-%02uT%02u:%02u:%02uZ",
                  static_cast<unsigned>(time.wYear), static_cast<unsigned>(time.wMonth),
                  static_cast<unsigned>(time.wDay), static_cast<unsigned>(time.wHour),
                  static_cast<unsigned>(time.wMinute), static_cast<unsigned>(time.wSecond));
    if (i) output << ',';
    output << "{\"id\":" << job.JobId << ",\"documentName\":" << Json(job.pDocument)
              << ",\"status\":" << Json(flags.c_str()) << ",\"submittedAt\":\"" << timestamp << "\"}";
  }
  output << "]}\n";
}

void Cancel(std::ostream& output, const wchar_t* name, DWORD id, const wchar_t* title) {
  const auto queue = OpenQueue(name);
  const auto info = ReadSpooler("GetJobW", [&](BYTE* data, DWORD size, DWORD* needed) {
    return GetJobW(queue.get(), id, 1, data, size, needed);
  });
  const auto& job = *reinterpret_cast<const JOB_INFO_1W*>(info.data());
  if (!job.pDocument || std::wstring(job.pDocument) != title ||
      (job.Status & (JOB_STATUS_PRINTED | JOB_STATUS_COMPLETE | JOB_STATUS_DELETING | JOB_STATUS_DELETED))) {
    output << "{\"cancelled\":0}\n";
    return;
  }
  if (!SetJobW(queue.get(), id, 0, nullptr, JOB_CONTROL_DELETE)) WinError("SetJobW");
  output << "{\"cancelled\":1}\n";
}

class Driver {
 public:
  explicit Driver(const wchar_t* name) : name_(name), queue_(OpenQueue(name)), info_(QueueInfo(queue_.get())) {
    const auto& printer = *reinterpret_cast<const PRINTER_INFO_2W*>(info_.data());
    port_ = printer.pPortName;
    const LONG size = Properties(nullptr, nullptr, 0);
    if (size < static_cast<LONG>(sizeof(DEVMODEW))) throw std::runtime_error("Printer DEVMODE is unavailable");
    mode_.resize(static_cast<size_t>(size));
    if (Properties(Mode(), nullptr, DM_OUT_BUFFER) != IDOK) WinError("DocumentPropertiesW (read)");
  }

  DEVMODEW* Mode() { return reinterpret_cast<DEVMODEW*>(mode_.data()); }

  void Apply() {
    if (Properties(Mode(), Mode(), DM_IN_BUFFER | DM_OUT_BUFFER) != IDOK) {
      WinError("DocumentPropertiesW (validate)");
    }
  }

  void ShowPreferences() {
    const LONG result = Properties(Mode(), Mode(), DM_IN_BUFFER | DM_OUT_BUFFER | DM_IN_PROMPT);
    if (result == IDCANCEL) return;
    if (result != IDOK) WinError("DocumentPropertiesW (preferences)");
    PRINTER_INFO_9W settings{Mode()};
    if (!SetPrinterW(queue_.get(), 9, reinterpret_cast<BYTE*>(&settings), 0)) {
      WinError("SetPrinterW (preferences)");
    }
  }

  template <typename T>
  std::vector<T> Capabilities(WORD capability) {
    const int count = DeviceCapabilitiesW(name_.c_str(), port_, capability, nullptr, Mode());
    if (count <= 0) return {};
    std::vector<T> values(static_cast<size_t>(count));
    const int read = DeviceCapabilitiesW(name_.c_str(), port_, capability,
                                        reinterpret_cast<LPWSTR>(values.data()), Mode());
    if (read != count) throw std::runtime_error("Printer driver capabilities changed during query");
    return values;
  }

 private:
  LONG Properties(DEVMODEW* out, DEVMODEW* in, DWORD flags) {
    return DocumentPropertiesW(nullptr, queue_.get(), name_.data(), out, in, flags);
  }

  std::wstring name_;
  Queue queue_;
  std::vector<BYTE> info_;
  const wchar_t* port_ = nullptr;
  std::vector<BYTE> mode_;
};

void SetQuality(Driver& driver, int dpi, bool high) {
  auto* mode = driver.Mode();
  if (high) {
    mode->dmFields = (mode->dmFields | DM_PRINTQUALITY) & ~DM_YRESOLUTION;
    mode->dmPrintQuality = DMRES_HIGH;
    mode->dmYResolution = 0;
    return;
  }
  for (const auto& resolution : driver.Capabilities<POINT>(DC_ENUMRESOLUTIONS)) {
    if (resolution.x == dpi && resolution.y == dpi) {
      mode->dmFields |= DM_PRINTQUALITY | DM_YRESOLUTION;
      mode->dmPrintQuality = static_cast<short>(dpi);
      mode->dmYResolution = static_cast<short>(dpi);
      return;
    }
  }
}

void PrintCapabilities(std::ostream& output, const wchar_t* name) {
  Driver driver(name);
  const auto resolutions = driver.Capabilities<POINT>(DC_ENUMRESOLUTIONS);
  SetQuality(driver, 0, true);
  driver.Apply();
  const auto& mode = *driver.Mode();
  const bool high = (mode.dmFields & DM_PRINTQUALITY) && mode.dmPrintQuality == DMRES_HIGH;
  output << "{\"high\":" << (high ? "true" : "null") << ",\"resolutions\":[";
  bool first = true;
  for (const auto& value : resolutions) {
    if (value.x <= 0 || value.y <= 0) continue;
    if (!first) output << ',';
    first = false;
    output << '"' << value.x << " x " << value.y << '"';
  }
  output << "]}\n";
}

void SetPaper(Driver& driver, bool landscape) {
  const auto sizes = driver.Capabilities<POINT>(DC_PAPERSIZE);
  const auto codes = driver.Capabilities<WORD>(DC_PAPERS);
  if (sizes.size() != codes.size()) throw std::runtime_error("Inconsistent printer paper capabilities");
  size_t index = 0;
  for (; index < sizes.size(); ++index) {
    if (std::abs(sizes[index].x - 1016) <= 8 && std::abs(sizes[index].y - 1524) <= 8) break;
  }
  if (index == sizes.size()) throw std::runtime_error("Printer has no 4 x 6 inch paper size");
  auto* mode = driver.Mode();
  mode->dmFields = (mode->dmFields | DM_PAPERSIZE | DM_ORIENTATION | DM_COPIES)
      & ~(DM_PAPERLENGTH | DM_PAPERWIDTH | DM_FORMNAME);
  mode->dmPaperSize = static_cast<short>(codes[index]);
  mode->dmOrientation = landscape ? DMORIENT_LANDSCAPE : DMORIENT_PORTRAIT;
  mode->dmCopies = 1;
}

class Imaging {
 public:
  Imaging() {
    Gdiplus::GdiplusStartupInput input;
    if (Gdiplus::GdiplusStartup(&token_, &input, nullptr) != Gdiplus::Ok) {
      throw std::runtime_error("Could not initialize GDI+");
    }
  }
  ~Imaging() { Gdiplus::GdiplusShutdown(token_); }
 private:
  ULONG_PTR token_ = 0;
};

struct DeleteContext {
  void operator()(HDC context) const { DeleteDC(context); }
};

int PrintPhoto(std::ostream& output, const wchar_t* name, const wchar_t* file, const wchar_t* title, int copies,
               int dpi, bool high, bool layoutOnly, bool& submissionAttempted) {
  const Imaging imaging;
  Gdiplus::Image image(file);
  if (image.GetLastStatus() != Gdiplus::Ok || !image.GetWidth() || !image.GetHeight()) {
    throw std::runtime_error("Could not decode the image");
  }
  Driver driver(name);
  const bool landscape = image.GetWidth() > image.GetHeight();
  SetPaper(driver, landscape);
  SetQuality(driver, dpi, high);
  driver.Apply();

  const std::unique_ptr<std::remove_pointer_t<HDC>, DeleteContext> context(
      CreateDCW(nullptr, name, nullptr, driver.Mode()));
  if (!context) WinError("CreateDCW");
  const int areaWidth = GetDeviceCaps(context.get(), HORZRES);
  const int areaHeight = GetDeviceCaps(context.get(), VERTRES);
  const int driverX = GetDeviceCaps(context.get(), LOGPIXELSX);
  const int driverY = GetDeviceCaps(context.get(), LOGPIXELSY);
  if (areaWidth <= 0 || areaHeight <= 0 || driverX <= 0 || driverY <= 0) {
    throw std::runtime_error("Printer returned an invalid printable area");
  }
  const double paperWidth = static_cast<double>(GetDeviceCaps(context.get(), PHYSICALWIDTH)) / driverX;
  const double paperHeight = static_cast<double>(GetDeviceCaps(context.get(), PHYSICALHEIGHT)) / driverY;
  if (std::abs(paperWidth - (landscape ? 6 : 4)) > 0.12 ||
      std::abs(paperHeight - (landscape ? 4 : 6)) > 0.12) {
    throw std::runtime_error("Driver did not apply the requested 4 x 6 inch paper and orientation");
  }
  const double scale = (std::min)(static_cast<double>(areaWidth) / driverX / image.GetWidth(),
                                 static_cast<double>(areaHeight) / driverY / image.GetHeight());
  const double widthInches = image.GetWidth() * scale;
  const double heightInches = image.GetHeight() * scale;
  const int width = (std::max)(1, static_cast<int>(std::lround(widthInches * driverX)));
  const int height = (std::max)(1, static_cast<int>(std::lround(heightInches * driverY)));
  const int rasterWidth = (std::max)(1, static_cast<int>(std::lround(widthInches * dpi)));
  const int rasterHeight = (std::max)(1, static_cast<int>(std::lround(heightInches * dpi)));
  Gdiplus::Bitmap bitmap(rasterWidth, rasterHeight, PixelFormat32bppRGB);
  {
    Gdiplus::Graphics graphics(&bitmap);
    if (graphics.Clear(Gdiplus::Color(static_cast<Gdiplus::ARGB>(Gdiplus::Color::White))) != Gdiplus::Ok ||
        graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic) != Gdiplus::Ok ||
        graphics.DrawImage(&image, 0, 0, rasterWidth, rasterHeight) != Gdiplus::Ok) {
      throw std::runtime_error("Could not render the print bitmap");
    }
  }
  if (layoutOnly) {
    output << "{\"landscape\":" << (landscape ? "true" : "false")
              << ",\"dpiX\":" << driverX << ",\"dpiY\":" << driverY
              << ",\"paperWidth\":" << paperWidth << ",\"paperHeight\":" << paperHeight
              << ",\"quality\":" << driver.Mode()->dmPrintQuality
              << ",\"rasterWidth\":" << rasterWidth << ",\"rasterHeight\":" << rasterHeight << "}\n";
    return 0;
  }

  const Gdiplus::Rect rect(0, 0, rasterWidth, rasterHeight);
  Gdiplus::BitmapData pixels{};
  if (bitmap.LockBits(&rect, Gdiplus::ImageLockModeRead, PixelFormat32bppRGB, &pixels) != Gdiplus::Ok) {
    throw std::runtime_error("Could not read the print bitmap");
  }
  BITMAPINFO dib{};
  dib.bmiHeader.biSize = sizeof(dib.bmiHeader);
  dib.bmiHeader.biWidth = rasterWidth;
  dib.bmiHeader.biHeight = -rasterHeight;
  dib.bmiHeader.biPlanes = 1;
  dib.bmiHeader.biBitCount = 32;
  dib.bmiHeader.biCompression = BI_RGB;
  const void* data = pixels.Scan0;
  std::vector<BYTE> contiguous;
  const size_t rowBytes = static_cast<size_t>(rasterWidth) * 4;
  if (pixels.Stride != static_cast<int>(rowBytes)) {
    contiguous.resize(rowBytes * static_cast<size_t>(rasterHeight));
    for (int row = 0; row < rasterHeight; ++row) {
      std::memcpy(contiguous.data() + static_cast<size_t>(row) * rowBytes,
                  static_cast<const BYTE*>(pixels.Scan0) + static_cast<std::ptrdiff_t>(row) * pixels.Stride, rowBytes);
    }
    data = contiguous.data();
  }

  DOCINFOW document{};
  document.cbSize = sizeof(document);
  document.lpszDocName = title;
  submissionAttempted = true;
  const int id = StartDocW(context.get(), &document);
  if (id <= 0) WinError("StartDocW");
  try {
    for (int copy = 0; copy < copies; ++copy) {
      if (StartPage(context.get()) <= 0) WinError("StartPage");
      SetStretchBltMode(context.get(), HALFTONE);
      SetBrushOrgEx(context.get(), 0, 0, nullptr);
      const int drawn = StretchDIBits(context.get(), (areaWidth - width) / 2, (areaHeight - height) / 2,
                                     width, height, 0, 0, rasterWidth, rasterHeight,
                                     data, &dib, DIB_RGB_COLORS, SRCCOPY);
      if (drawn == static_cast<int>(GDI_ERROR) || drawn == 0) WinError("StretchDIBits");
      if (EndPage(context.get()) <= 0) WinError("EndPage");
    }
    if (EndDoc(context.get()) <= 0) WinError("EndDoc");
  } catch (...) {
    AbortDoc(context.get());
    bitmap.UnlockBits(&pixels);
    throw;
  }
  bitmap.UnlockBits(&pixels);
  output << "{\"jobId\":" << id << "}\n";
  return 0;
}

long long Number(const wchar_t* value, long long min, long long max) {
  size_t end = 0;
  const auto number = std::stoll(value, &end);
  if (value[end] != L'\0' || number < min || number > max) throw std::runtime_error("Invalid numeric argument");
  return number;
}

using PrinterContext = std::unique_ptr<std::remove_pointer_t<HDC>, DeleteContext>;

PrinterContext PickupContext(const wchar_t* name, Driver& driver, int width, int height, WORD code) {
  auto* mode = driver.Mode();
  mode->dmFields = (mode->dmFields | DM_PAPERSIZE | DM_ORIENTATION | DM_COPIES)
      & ~(DM_PAPERLENGTH | DM_PAPERWIDTH | DM_FORMNAME);
  mode->dmPaperSize = static_cast<short>(code);
  if (code == DMPAPER_USER) {
    mode->dmFields |= DM_PAPERLENGTH | DM_PAPERWIDTH;
    mode->dmPaperWidth = static_cast<short>(std::lround(width / 100.0));
    mode->dmPaperLength = static_cast<short>(std::lround(height / 100.0));
  }
  mode->dmOrientation = DMORIENT_PORTRAIT;
  mode->dmCopies = 1;
  if (mode->dmFields & DM_DUPLEX) mode->dmDuplex = DMDUP_SIMPLEX;
  driver.Apply();
  PrinterContext context(CreateDCW(L"WINSPOOL", name, nullptr, mode));
  if (!context) return {};
  const int dpiX = GetDeviceCaps(context.get(), LOGPIXELSX);
  const int dpiY = GetDeviceCaps(context.get(), LOGPIXELSY);
  constexpr double micronsPerInch = 25400.0;
  constexpr double tolerance = 508.0;
  if (dpiX <= 0 || dpiY <= 0 ||
      std::abs(micronsPerInch * GetDeviceCaps(context.get(), PHYSICALWIDTH) / dpiX - width) > tolerance ||
      std::abs(micronsPerInch * GetDeviceCaps(context.get(), PHYSICALHEIGHT) / dpiY - height) > tolerance) {
    return {};
  }
  return context;
}

bool RegisterForm(const wchar_t* name, const wchar_t* label, int width, int height) {
  HANDLE handle = nullptr;
  PRINTER_DEFAULTSW access{nullptr, nullptr, PRINTER_ACCESS_ADMINISTER | PRINTER_ACCESS_USE};
  if (!OpenPrinterW(const_cast<wchar_t*>(name), &handle, &access)) return false;
  const Queue printer(handle);
  FORM_INFO_1W form{FORM_PRINTER, const_cast<wchar_t*>(label), {width, height}, {0, 0, width, height}};
  AddFormW(handle, 1, reinterpret_cast<BYTE*>(&form));
  try {
    const auto result = ReadSpooler("GetFormW", [&](BYTE* data, DWORD size, DWORD* needed) {
      return GetFormW(handle, const_cast<wchar_t*>(label), 1, data, size, needed);
    });
    const auto& saved = *reinterpret_cast<const FORM_INFO_1W*>(result.data());
    return saved.Size.cx == width && saved.Size.cy == height;
  } catch (const std::exception&) {
    return false;
  }
}

struct WinRtApartment {
  WinRtApartment() { winrt::init_apartment(winrt::apartment_type::multi_threaded); }
  ~WinRtApartment() { winrt::uninit_apartment(); }
};

int PrintPickup(HDC context, const wchar_t* filename, const wchar_t* title,
                int width, int height, bool& submissionAttempted) {
  const WinRtApartment apartment;
  using namespace winrt::Windows;
  Data::Pdf::PdfDocument pdf{nullptr};
  try {
    const auto file = Storage::StorageFile::GetFileFromPathAsync(filename).get();
    pdf = Data::Pdf::PdfDocument::LoadFromFileAsync(file).get();
    const auto count = pdf.PageCount();
    if (count == 0 || count > 500) return -1;
    for (uint32_t index = 0; index < count; ++index) {
      const auto page = pdf.GetPage(index);
      const auto size = page.Size();
      page.Close();
      if (std::abs(size.Width * 25400.0 / 96 - width) > 254 ||
          std::abs(size.Height * 25400.0 / 96 - height) > 254) return -1;
    }
  } catch (const winrt::hresult_error&) {
    return -1;
  }

  const Imaging imaging;
  const int paperWidth = GetDeviceCaps(context, PHYSICALWIDTH);
  const int paperHeight = GetDeviceCaps(context, PHYSICALHEIGHT);
  const int x = -GetDeviceCaps(context, PHYSICALOFFSETX);
  const int y = -GetDeviceCaps(context, PHYSICALOFFSETY);
  DOCINFOW document{};
  document.cbSize = sizeof(document);
  document.lpszDocName = title;
  submissionAttempted = true;
  const int id = StartDocW(context, &document);
  if (id <= 0) WinError("StartDocW (pickup)");
  try {
    for (uint32_t index = 0; index < pdf.PageCount(); ++index) {
      const auto page = pdf.GetPage(index);
      const Storage::Streams::InMemoryRandomAccessStream rendered;
      const Data::Pdf::PdfPageRenderOptions options;
      options.DestinationWidth(static_cast<uint32_t>(std::lround(width * 600.0 / 25400)));
      options.DestinationHeight(static_cast<uint32_t>(std::lround(height * 600.0 / 25400)));
      page.RenderToStreamAsync(rendered, options).get();
      page.Close();
      const Storage::Streams::DataReader reader(rendered.GetInputStreamAt(0));
      const auto size = rendered.Size();
      if (size == 0 || size > 256 * 1024 * 1024) throw std::runtime_error("Invalid PDF page bitmap");
      std::vector<BYTE> bytes(static_cast<size_t>(size));
      if (reader.LoadAsync(static_cast<uint32_t>(size)).get() != size) {
        throw std::runtime_error("Could not read the rendered PDF page");
      }
      reader.ReadBytes(bytes);
      winrt::com_ptr<IStream> stream;
      stream.attach(SHCreateMemStream(bytes.data(), static_cast<UINT>(bytes.size())));
      if (!stream) throw std::runtime_error("Could not open the rendered PDF page");
      Gdiplus::Image image(stream.get());
      if (image.GetLastStatus() != Gdiplus::Ok) throw std::runtime_error("Invalid rendered PDF page");
      if (StartPage(context) <= 0) WinError("StartPage (pickup)");
      {
        Gdiplus::Graphics graphics(context);
        if (graphics.SetPageUnit(Gdiplus::UnitPixel) != Gdiplus::Ok ||
            graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic) != Gdiplus::Ok ||
            graphics.DrawImage(&image, x, y, paperWidth, paperHeight) != Gdiplus::Ok) {
          throw std::runtime_error("Could not draw the rendered PDF page");
        }
      }
      if (EndPage(context) <= 0) WinError("EndPage (pickup)");
    }
    if (EndDoc(context) <= 0) WinError("EndDoc (pickup)");
  } catch (...) {
    AbortDoc(context);
    throw;
  }
  return id;
}

void Pickup(std::ostream& output, int argc, wchar_t** argv, bool& submissionAttempted) {
  const std::wstring operation(argv[0]);
  const bool print = operation == L"pickup-print";
  const bool registerPaper = operation == L"pickup-register";
  if (argc != (print ? 6 : registerPaper ? 5 : 4)) throw std::runtime_error("Invalid pickup arguments");
  const auto* printer = argv[1];
  const int width = static_cast<int>(Number(argv[2], 30000, 300000));
  const int height = static_cast<int>(Number(argv[3], 30000, 400000));
  Driver driver(printer);
  const auto sizes = driver.Capabilities<POINT>(DC_PAPERSIZE);
  const auto codes = driver.Capabilities<WORD>(DC_PAPERS);
  PrinterContext context;
  for (size_t i = 0; i < (std::min)(sizes.size(), codes.size()); ++i) {
    if (codes[i] == DMPAPER_USER || std::abs(sizes[i].x * 100 - width) > 508 ||
        std::abs(sizes[i].y * 100 - height) > 508) continue;
    context = PickupContext(printer, driver, width, height, codes[i]);
    if (context) break;
  }
  const bool listed = static_cast<bool>(context);
  if (!listed) context = PickupContext(printer, driver, width, height, DMPAPER_USER);
  if (!context) {
    output << "{\"paper\":\"unsupported\"}";
  } else if (print) {
    const int id = PrintPickup(context.get(), argv[4], argv[5], width, height, submissionAttempted);
    if (id > 0) output << "{\"jobId\":" << id << '}';
    else output << "{\"invalidPdf\":true}";
  } else {
    const char* paper = listed ? "listed" :
        registerPaper && RegisterForm(printer, argv[4], width, height) ? "registered" : "custom";
    output << "{\"paper\":\"" << paper << "\"}";
  }
}

void Preferences(std::ostream& output, const wchar_t* name) {
  Driver driver(name);
  driver.ShowPreferences();
  output << "{\"opened\":true}";
}

}  // namespace

extern "C" __declspec(dllexport) void LvpaiFreePrintResult(char* result) noexcept {
  delete[] result;
}

extern "C" __declspec(dllexport) char* LvpaiPrint(int argc, wchar_t** argv,
                                                int* status) noexcept {
  bool submissionAttempted = false;
  try {
    std::ostringstream output;
    try {
      *status = 0;
      if (argc < 1) throw std::runtime_error("Missing print operation");
      const std::wstring operation(argv[0]);
      if (operation == L"list" && argc == 1) ListPrinters(output);
      else if (operation == L"drivers" && argc == 1) ListPrinterDrivers(output);
      else if (operation == L"status" && argc == 2) PrinterStatus(output, argv[1]);
      else if (operation == L"capabilities" && argc == 2) PrintCapabilities(output, argv[1]);
      else if (operation == L"preferences" && argc == 2) Preferences(output, argv[1]);
      else if (operation == L"pickup-print" || operation == L"pickup-check" ||
               operation == L"pickup-register") Pickup(output, argc, argv, submissionAttempted);
      else if (operation == L"cancel" && argc == 4) {
        Cancel(output, argv[1], static_cast<DWORD>(Number(argv[2], 1, MAXDWORD)), argv[3]);
      } else if ((operation == L"print" || operation == L"layout") && argc == 7) {
        *status = PrintPhoto(output, argv[1], argv[2], argv[3],
                             static_cast<int>(Number(argv[4], 1, 32767)),
                             static_cast<int>(Number(argv[5], 72, 1200)),
                             Number(argv[6], 0, 1) == 1,
                             operation == L"layout", submissionAttempted);
      } else throw std::runtime_error("Invalid print operation or arguments");
    } catch (const winrt::hresult_error& error) {
      *status = submissionAttempted ? 3 : 2;
      output.str(Utf8(error.message().c_str()));
    } catch (const std::exception& error) {
      *status = submissionAttempted ? 3 : 2;
      output.str(error.what());
    }
    const auto value = output.str();
    auto result = std::make_unique<char[]>(value.size() + 1);
    std::memcpy(result.get(), value.c_str(), value.size() + 1);
    return result.release();
  } catch (...) {
    *status = submissionAttempted ? 3 : 2;
    return nullptr;
  }
}
