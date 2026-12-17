#include <windows.h>
#include <winspool.h>
#include <gdiplus.h>
#include <shlwapi.h>
#include <prntvpt.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Storage.h>
#include <winrt/Windows.Storage.Streams.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cmath>
#include <cstring>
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
  const wchar_t* Name() const { return name_.c_str(); }
  const wchar_t* DriverName() const {
    return reinterpret_cast<const PRINTER_INFO_2W*>(info_.data())->pDriverName;
  }
  void UseMode(const DEVMODEW* mode, size_t size) {
    if (size < sizeof(DEVMODEW) || size != mode_.size() ||
        mode->dmSize != Mode()->dmSize ||
        mode->dmDriverExtra != Mode()->dmDriverExtra ||
        mode->dmDriverVersion != Mode()->dmDriverVersion ||
        static_cast<size_t>(mode->dmSize) + mode->dmDriverExtra > size) {
      throw std::runtime_error("PrintTicket returned an incompatible printer DEVMODE");
    }
    std::memcpy(mode_.data(), mode, size);
  }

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

void RequestHighQuality(Driver& driver) {
  auto* mode = driver.Mode();
  mode->dmFields = (mode->dmFields | DM_PRINTQUALITY) & ~DM_YRESOLUTION;
  mode->dmPrintQuality = DMRES_HIGH;
  mode->dmYResolution = 0;
}

void PrintCapabilities(std::ostream& output, const wchar_t* name) {
  Driver driver(name);
  const auto resolutions = driver.Capabilities<POINT>(DC_ENUMRESOLUTIONS);
  RequestHighQuality(driver);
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

using PhotoDeviceContext = std::unique_ptr<std::remove_pointer_t<HDC>, DeleteContext>;

PhotoDeviceContext OpenPhotoDevice(Driver& driver, const wchar_t* name, bool landscape, bool high) {
  SetPaper(driver, landscape);
  if (high) RequestHighQuality(driver);
  driver.Apply();

  PhotoDeviceContext context(CreateDCW(nullptr, name, nullptr, driver.Mode()));
  if (!context) WinError("CreateDCW");
  return context;
}

POINT PhotoResolution(HDC context) {
  const POINT dpi{GetDeviceCaps(context, LOGPIXELSX), GetDeviceCaps(context, LOGPIXELSY)};
  if (dpi.x <= 0 || dpi.y <= 0) throw std::runtime_error("Printer returned an invalid resolution");
  return dpi;
}

std::pair<double, double> PhotoPaperSize(HDC context, POINT dpi, bool landscape) {
  const double width = static_cast<double>(GetDeviceCaps(context, PHYSICALWIDTH)) / dpi.x;
  const double height = static_cast<double>(GetDeviceCaps(context, PHYSICALHEIGHT)) / dpi.y;
  if (std::abs(width - (landscape ? 6 : 4)) > 0.12 ||
      std::abs(height - (landscape ? 4 : 6)) > 0.12) {
    throw std::runtime_error("Driver did not apply the requested 4 x 6 inch paper and orientation");
  }
  return {width, height};
}

struct PhotoOptions {
  std::wstring media, quality, resolution;
};

using winrt::Windows::Data::Xml::Dom::IXmlNode;
using winrt::Windows::Data::Xml::Dom::XmlDocument;

std::wstring Attribute(const IXmlNode& node, const wchar_t* name) {
  const auto attr = node.Attributes().GetNamedItem(name);
  return attr ? std::wstring(attr.InnerText()) : std::wstring{};
}

std::wstring LocalName(const std::wstring& name) {
  const auto colon = name.find(L':');
  return colon == std::wstring::npos ? name : name.substr(colon + 1);
}

IXmlNode TicketFeature(const XmlDocument& xml, const wchar_t* name) {
  for (const auto& node : xml.DocumentElement().ChildNodes()) {
    if (LocalName(std::wstring(node.NodeName())) == L"Feature" &&
        LocalName(Attribute(node, L"name")) == name) return node;
  }
  return nullptr;
}

struct TicketOption {
  std::wstring feature, name;
  std::wstring x, y;
  std::wstring Id() const { return LocalName(name); }
};

std::vector<TicketOption> TicketOptions(const XmlDocument& xml, const wchar_t* name) {
  std::vector<TicketOption> result;
  if (const auto feature = TicketFeature(xml, name)) {
    for (const auto& node : feature.ChildNodes()) {
      if (LocalName(std::wstring(node.NodeName())) != L"Option") continue;
      TicketOption option{Attribute(feature, L"name"), Attribute(node, L"name"), {}, {}};
      if (option.name.empty()) continue;
      for (const auto& prop : node.ChildNodes()) {
        if (LocalName(std::wstring(prop.NodeName())) != L"ScoredProperty") continue;
        const auto key = LocalName(Attribute(prop, L"name"));
        if (key == L"ResolutionX") option.x = prop.InnerText();
        if (key == L"ResolutionY") option.y = prop.InnerText();
      }
      result.push_back(std::move(option));
    }
  }
  return result;
}

std::wstring EscapeXml(const std::wstring& value) {
  std::wstring escaped;
  for (const auto ch : value) {
    if (ch == L'&') escaped += L"&amp;";
    else if (ch == L'"') escaped += L"&quot;";
    else if (ch == L'<') escaped += L"&lt;";
    else escaped += ch;
  }
  return escaped;
}

winrt::com_ptr<IStream> XmlStream(const std::wstring& xml = {}) {
  const auto utf8 = Utf8(xml.c_str());
  winrt::com_ptr<IStream> stream;
  stream.attach(SHCreateMemStream(utf8.empty() ? nullptr :
      reinterpret_cast<const BYTE*>(utf8.data()), static_cast<UINT>(utf8.size())));
  if (!stream) throw std::runtime_error("Could not create PrintTicket stream");
  return stream;
}

XmlDocument ReadXml(IStream* stream) {
  STATSTG stats{};
  winrt::check_hresult(stream->Stat(&stats, STATFLAG_NONAME));
  if (stats.cbSize.QuadPart == 0 || stats.cbSize.QuadPart > 8 * 1024 * 1024) {
    throw std::runtime_error("Invalid printer XML size");
  }
  std::string bytes(static_cast<size_t>(stats.cbSize.QuadPart), '\0');
  winrt::check_hresult(stream->Seek({}, STREAM_SEEK_SET, nullptr));
  ULONG read = 0;
  winrt::check_hresult(stream->Read(bytes.data(), static_cast<ULONG>(bytes.size()), &read));
  if (read != bytes.size()) throw std::runtime_error("Incomplete printer XML");
  XmlDocument xml;
  xml.LoadXml(winrt::to_hstring(bytes));
  return xml;
}

class PhotoComApartment {
 public:
  PhotoComApartment() {
    // The runner keeps this DLL for its process lifetime. Keep cached driver
    // COM objects valid between FFI workers and leave teardown to the process.
    static const HRESULT mta = [] {
      CO_MTA_USAGE_COOKIE cookie{};
      return CoIncrementMTAUsage(&cookie);
    }();
    winrt::check_hresult(mta);
    const auto hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (hr != RPC_E_CHANGED_MODE) winrt::check_hresult(hr);
    uninitialize_ = SUCCEEDED(hr);
  }
  ~PhotoComApartment() {
    if (uninitialize_) CoUninitialize();
  }
  PhotoComApartment(const PhotoComApartment&) = delete;
  PhotoComApartment& operator=(const PhotoComApartment&) = delete;

 private:
  bool uninitialize_ = false;
};

class PrintTicketProvider {
 public:
  explicit PrintTicketProvider(const wchar_t* printer) {
    winrt::check_hresult(PTOpenProvider(printer, 1, &handle_));
  }
  ~PrintTicketProvider() { PTCloseProvider(handle_); }
  PrintTicketProvider(const PrintTicketProvider&) = delete;
  PrintTicketProvider& operator=(const PrintTicketProvider&) = delete;

  winrt::com_ptr<IStream> Ticket(Driver& driver) const {
    auto stream = XmlStream();
    auto* mode = driver.Mode();
    winrt::check_hresult(PTConvertDevModeToPrintTicket(handle_,
        mode->dmSize + mode->dmDriverExtra, mode, kPTJobScope, stream.get()));
    Rewind(stream.get());
    return stream;
  }

  XmlDocument Capabilities(Driver& driver) const {
    auto stream = XmlStream();
    const auto ticket = Ticket(driver);
    winrt::check_hresult(PTGetPrintCapabilities(handle_, ticket.get(), stream.get(), nullptr));
    return ReadXml(stream.get());
  }

  void Apply(Driver& driver, const XmlDocument& capabilities,
             const std::vector<TicketOption>& options) const {
    auto base = Ticket(driver);
    std::wstring delta = LR"(<psf:PrintTicket xmlns:psf="http://schemas.microsoft.com/windows/2003/08/printing/printschemaframework" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema" version="1")";
    const auto attributes = capabilities.DocumentElement().Attributes();
    for (uint32_t index = 0; index < attributes.Length(); ++index) {
      const auto attribute = attributes.Item(index);
      const auto name = std::wstring(attribute.NodeName());
      if (name.rfind(L"xmlns:", 0) == 0 && name != L"xmlns:psf" &&
          name != L"xmlns:xsi" && name != L"xmlns:xsd") {
        delta += L" " + name + L"=\"" + EscapeXml(std::wstring(attribute.InnerText())) + L"\"";
      }
    }
    delta += L">";
    for (const auto& option : options) {
      delta += L"<psf:Feature name=\"" + EscapeXml(option.feature) + L"\"><psf:Option name=\"" +
          EscapeXml(option.name) + L"\">";
      if (!option.x.empty() && !option.y.empty()) {
        const auto prefix = option.feature.substr(0, option.feature.find(L':') + 1);
        delta += L"<psf:ScoredProperty name=\"" + prefix +
            L"ResolutionX\"><psf:Value xsi:type=\"xsd:integer\">" + EscapeXml(option.x) +
            L"</psf:Value></psf:ScoredProperty><psf:ScoredProperty name=\"" + prefix +
            L"ResolutionY\"><psf:Value xsi:type=\"xsd:integer\">" + EscapeXml(option.y) +
            L"</psf:Value></psf:ScoredProperty>";
      }
      delta += L"</psf:Option></psf:Feature>";
    }
    delta += L"</psf:PrintTicket>";
    auto changes = XmlStream(delta);
    auto result = XmlStream();
    winrt::check_hresult(PTMergeAndValidatePrintTicket(handle_, base.get(), changes.get(),
        kPTJobScope, result.get(), nullptr));
    Rewind(result.get());
    ULONG size = 0;
    PDEVMODE mode = nullptr;
    winrt::check_hresult(PTConvertPrintTicketToDevMode(handle_, result.get(),
        kUserDefaultDevmode, kPTJobScope, &size, &mode, nullptr));
    const std::unique_ptr<DEVMODEW, decltype(&PTReleaseMemory)> owned(mode, PTReleaseMemory);
    if (!owned) throw std::runtime_error("PrintTicket did not return a printer DEVMODE");
    driver.UseMode(owned.get(), size);
    driver.Apply();
    const auto applied = ReadXml(Ticket(driver).get());
    for (const auto& option : options) {
      const auto entries = TicketOptions(applied, LocalName(option.feature).c_str());
      if (entries.size() != 1 || entries.front().Id() != option.Id() ||
          entries.front().x != option.x || entries.front().y != option.y) {
        throw std::runtime_error("The driver did not keep the requested quality or resolution");
      }
    }
  }

 private:
  static void Rewind(IStream* stream) {
    winrt::check_hresult(stream->Seek({}, STREAM_SEEK_SET, nullptr));
  }
  HPTPROVIDER handle_ = nullptr;
};

TicketOption FindTicketOption(const XmlDocument& xml, const wchar_t* feature,
                              const std::wstring& id) {
  const auto options = TicketOptions(xml, feature);
  const auto matches = [&](const auto& option) { return option.Id() == id; };
  if (std::count_if(options.begin(), options.end(), matches) != 1 ||
      id == L"AdvancedSetting") {
    throw std::runtime_error("The saved quality or resolution is not available for this queue");
  }
  return *std::find_if(options.begin(), options.end(), matches);
}

struct PhotoMode {
  PhotoDeviceContext context;
  POINT dpi;
};

PhotoMode PreparePhoto(Driver& driver, bool landscape, bool legacyHigh,
                       const PhotoOptions& options) {
  SetPaper(driver, landscape);
  const short paper = driver.Mode()->dmPaperSize;
  DWORD media = 0;
  if (!options.media.empty()) {
    const auto ids = driver.Capabilities<DWORD>(DC_MEDIATYPES);
    const auto match = std::find_if(ids.begin(), ids.end(), [&](DWORD id) {
      return std::to_wstring(id) == options.media;
    });
    if (match == ids.end()) throw std::runtime_error("The saved paper type is not available for this queue");
    media = *match;
    driver.Mode()->dmFields |= DM_MEDIATYPE;
    driver.Mode()->dmMediaType = media;
  }
  if (legacyHigh && options.quality.empty() && options.resolution.empty()) RequestHighQuality(driver);
  driver.Apply();

  if (!options.quality.empty() || !options.resolution.empty()) {
    const PrintTicketProvider provider(driver.Name());
    const auto capabilities = provider.Capabilities(driver);
    std::vector<TicketOption> desired;
    if (!options.quality.empty()) {
      desired.push_back(FindTicketOption(capabilities, L"PageOutputQuality", options.quality));
    }
    if (!options.resolution.empty()) {
      const auto option = FindTicketOption(capabilities, L"PageResolution", options.resolution);
      if (option.x.empty() || option.y.empty()) {
        throw std::runtime_error("The driver did not publish DPI for the requested resolution");
      }
      desired.push_back(option);
    }
    provider.Apply(driver, capabilities, desired);
  }

  const auto* mode = driver.Mode();
  if ((!options.media.empty() && (!(mode->dmFields & DM_MEDIATYPE) || mode->dmMediaType != media)) ||
      mode->dmPaperSize != paper ||
      mode->dmOrientation != (landscape ? DMORIENT_LANDSCAPE : DMORIENT_PORTRAIT) ||
      mode->dmCopies != 1) {
    throw std::runtime_error("The driver did not keep the requested media, 4 x 6 paper or orientation");
  }
  PhotoDeviceContext context(CreateDCW(nullptr, driver.Name(), nullptr, driver.Mode()));
  if (!context) WinError("CreateDCW");
  const auto dpi = PhotoResolution(context.get());
  PhotoPaperSize(context.get(), dpi, landscape);
  return {std::move(context), dpi};
}

void JsonString(std::ostream& output, const std::wstring& value) {
  output << '"';
  for (const auto ch : Utf8(value.c_str())) {
    if (ch == '"' || ch == '\\') output << '\\' << ch;
    else if (static_cast<unsigned char>(ch) < 32)
      output << "\\u00" << "0123456789abcdef"[(ch >> 4) & 15] << "0123456789abcdef"[ch & 15];
    else output << ch;
  }
  output << '"';
}

using PhotoChoices = std::vector<std::pair<std::wstring, std::wstring>>;

void WriteChoices(std::ostream& output, const PhotoChoices& choices) {
  output << '[';
  bool first = true;
  for (const auto& [id, label] : choices) {
    if (!std::exchange(first, false)) output << ',';
    output << "{\"id\":";
    JsonString(output, id);
    output << ",\"label\":";
    JsonString(output, label);
    output << '}';
  }
  output << ']';
}

void PhotoSettings(std::ostream& output, const wchar_t* name, bool legacyHigh,
                   const PhotoOptions& options, bool includeChoices) {
  const PhotoComApartment apartment;
  Driver defaults(name);
  const auto baseline = PreparePhoto(defaults, false, false, {});
  Driver current(name);
  POINT effective{};
  std::wstring optionError;
  try {
    effective = PreparePhoto(current, false, legacyHigh, options).dpi;
    if (!includeChoices) {
      Driver landscape(name);
      PreparePhoto(landscape, true, legacyHigh, options);
    }
  } catch (const std::exception& error) {
    if (!includeChoices) throw;
    optionError = winrt::to_hstring(error.what());
  } catch (const winrt::hresult_error& error) {
    if (!includeChoices) throw;
    optionError = error.message();
  }
  if (!includeChoices) {
    output << "{\"dpiX\":" << effective.x << ",\"dpiY\":" << effective.y << '}';
    return;
  }

  PhotoChoices media, quality, resolution;
  const auto usable = [&](const PhotoOptions& candidate) {
    try {
      Driver portrait(name), landscape(name);
      PreparePhoto(portrait, false, legacyHigh, candidate);
      PreparePhoto(landscape, true, legacyHigh, candidate);
      return true;
    } catch (const std::exception&) {
      return false;
    } catch (const winrt::hresult_error&) {
      return false;
    }
  };
  const auto active = optionError.empty() ? options : PhotoOptions{};
  const auto codes = defaults.Capabilities<DWORD>(DC_MEDIATYPES);
  const auto names = defaults.Capabilities<std::array<wchar_t, 64>>(DC_MEDIATYPENAMES);
  std::wstring defaultMedia;
  if (codes.size() == names.size()) {
    for (size_t i = 0; i < codes.size(); ++i) {
      if (std::count(codes.begin(), codes.end(), codes[i]) != 1) continue;
      const std::wstring label(names[i].begin(), std::find(names[i].begin(), names[i].end(), L'\0'));
      if (label.empty()) continue;
      if ((defaults.Mode()->dmFields & DM_MEDIATYPE) && defaults.Mode()->dmMediaType == codes[i])
        defaultMedia = label;
      const auto id = std::to_wstring(codes[i]);
      if (usable({id, {}, {}})) media.emplace_back(id, label);
    }
  }

  std::wstring defaultQuality, defaultResolution, ticketError;
  try {
    const PrintTicketProvider provider(name);
    const auto ticket = ReadXml(provider.Ticket(defaults).get());
    if (const auto entries = TicketOptions(ticket, L"PageOutputQuality"); entries.size() == 1)
      defaultQuality = entries.front().Id();
    if (const auto entries = TicketOptions(ticket, L"PageResolution"); entries.size() == 1 &&
        !entries.front().x.empty() && !entries.front().y.empty())
      defaultResolution = entries.front().x + L" x " + entries.front().y + L" DPI";
    Driver query(name);
    PreparePhoto(query, false, false, {active.media, {}, {}});
    const auto caps = provider.Capabilities(query);
    for (const auto& option : TicketOptions(caps, L"PageOutputQuality")) {
      const auto id = option.Id();
      if (id != L"AdvancedSetting" && usable({active.media, id, active.resolution}))
        quality.emplace_back(id, id);
    }
    for (const auto& option : TicketOptions(caps, L"PageResolution")) {
      const auto id = option.Id();
      if (!option.x.empty() && !option.y.empty() && usable({active.media, active.quality, id}))
        resolution.emplace_back(id, option.x + L" x " + option.y + L" DPI (" + id + L")");
    }
  } catch (const std::exception& error) {
    ticketError = winrt::to_hstring(error.what());
  } catch (const winrt::hresult_error& error) {
    ticketError = error.message();
  }

  output << "{\"driverName\":";
  JsonString(output, defaults.DriverName() ? defaults.DriverName() : L"");
  output << ",\"dpiX\":" << effective.x << ",\"dpiY\":" << effective.y
         << ",\"defaultDpiX\":" << baseline.dpi.x << ",\"defaultDpiY\":" << baseline.dpi.y
         << ",\"defaultMedia\":";
  JsonString(output, defaultMedia);
  output << ",\"defaultQuality\":";
  JsonString(output, defaultQuality);
  output << ",\"defaultResolution\":";
  JsonString(output, defaultResolution);
  output << ",\"optionError\":";
  JsonString(output, optionError);
  output << ",\"ticketError\":";
  JsonString(output, ticketError);
  output << ",\"photoOptions\":{\"media\":";
  WriteChoices(output, media);
  output << ",\"quality\":";
  WriteChoices(output, quality);
  output << ",\"resolution\":";
  WriteChoices(output, resolution);
  output << "}}";
}

void ReadPhotoResolution(std::ostream& output, const wchar_t* name, bool high) {
  Driver driver(name);
  const auto context = OpenPhotoDevice(driver, name, false, high);
  const auto dpi = PhotoResolution(context.get());
  PhotoPaperSize(context.get(), dpi, false);
  output << "{\"dpiX\":" << dpi.x << ",\"dpiY\":" << dpi.y << '}';
}

int PrintPhoto(std::ostream& output, const wchar_t* name, const wchar_t* file, const wchar_t* title, int copies,
                bool high, const PhotoOptions& options, bool layoutOnly, bool& submissionAttempted) {
  const PhotoComApartment apartment;
  const Imaging imaging;
  // Keep the original RGB values for the printer driver, including P3 photos.
  Gdiplus::Image image(file, FALSE);
  if (image.GetLastStatus() != Gdiplus::Ok || !image.GetWidth() || !image.GetHeight()) {
    throw std::runtime_error("Could not decode the image");
  }
  Driver driver(name);
  const bool landscape = image.GetWidth() > image.GetHeight();
  const auto prepared = PreparePhoto(driver, landscape, high, options);
  const auto& context = prepared.context;
  const auto [driverX, driverY] = prepared.dpi;
  const int areaWidth = GetDeviceCaps(context.get(), HORZRES);
  const int areaHeight = GetDeviceCaps(context.get(), VERTRES);
  if (areaWidth <= 0 || areaHeight <= 0) {
    throw std::runtime_error("Printer returned an invalid printable area");
  }
  const auto [paperWidth, paperHeight] = PhotoPaperSize(context.get(), {driverX, driverY}, landscape);
  const double scale = (std::min)(static_cast<double>(areaWidth) / driverX / image.GetWidth(),
                                 static_cast<double>(areaHeight) / driverY / image.GetHeight());
  const double widthInches = image.GetWidth() * scale;
  const double heightInches = image.GetHeight() * scale;
  const int rasterWidth = (std::max)(1, static_cast<int>(std::lround(widthInches * driverX)));
  const int rasterHeight = (std::max)(1, static_cast<int>(std::lround(heightInches * driverY)));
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
              << ",\"media\":" << driver.Mode()->dmMediaType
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
      const int drawn = StretchDIBits(context.get(), (areaWidth - rasterWidth) / 2, (areaHeight - rasterHeight) / 2,
                                     rasterWidth, rasterHeight, 0, 0, rasterWidth, rasterHeight,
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
  output << "{\"jobId\":" << id << ",\"dpiX\":" << driverX << ",\"dpiY\":" << driverY << "}\n";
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
      if (operation == L"capabilities" && argc == 2) PrintCapabilities(output, argv[1]);
      else if (operation == L"photo-resolution" && argc == 3) {
        ReadPhotoResolution(output, argv[1], Number(argv[2], 0, 1) == 1);
      }
      else if ((operation == L"photo-settings" || operation == L"photo-validate") && argc == 6) {
        PhotoSettings(output, argv[1], Number(argv[2], 0, 1) == 1,
                      {argv[3], argv[4], argv[5]}, operation == L"photo-settings");
      }
      else if (operation == L"preferences" && argc == 2) Preferences(output, argv[1]);
      else if (operation == L"pickup-print" || operation == L"pickup-check" ||
               operation == L"pickup-register") Pickup(output, argc, argv, submissionAttempted);
      else if ((operation == L"print" || operation == L"layout") && (argc == 6 || argc == 9)) {
        *status = PrintPhoto(output, argv[1], argv[2], argv[3],
                             static_cast<int>(Number(argv[4], 1, 32767)),
                             Number(argv[5], 0, 1) == 1,
                             argc == 9 ? PhotoOptions{argv[6], argv[7], argv[8]} : PhotoOptions{},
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
