#include "shell_dialogs.h"

#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <string>
#include <vector>

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

namespace {

std::wstring Wide(const std::string& s) {
  if (s.empty()) return L"";
  const int n = ::MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring w(n, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), w.data(), n);
  return w;
}

std::string Utf8(const std::wstring& w) {
  if (w.empty()) return "";
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
  std::string s(n, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), s.data(), n, nullptr, nullptr);
  return s;
}

std::wstring Text(const EncodableMap& map, const char* key) {
  const auto it = map.find(EncodableValue(key));
  if (it == map.end()) return L"";
  const auto* s = std::get_if<std::string>(&it->second);
  return s == nullptr ? L"" : Wide(*s);
}

bool AddPath(IShellItem* item, EncodableList* out) {
  PWSTR path = nullptr;
  if (FAILED(item->GetDisplayName(SIGDN_FILESYSPATH, &path))) return false;
  out->push_back(EncodableValue(Utf8(path)));
  ::CoTaskMemFree(path);
  return true;
}

HRESULT Pick(HWND owner, const EncodableMap& args, EncodableList* out) {
  const std::wstring kind = Text(args, "kind"), title = Text(args, "title"), folder = Text(args, "folder"),
                     name = Text(args, "name"), filter = Text(args, "filter");
  const bool save = kind == L"save";
  ComPtr<IFileDialog> dialog;
  HRESULT hr = ::CoCreateInstance(save ? CLSID_FileSaveDialog : CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER,
                                  IID_PPV_ARGS(&dialog));
  if (FAILED(hr)) return hr;

  FILEOPENDIALOGOPTIONS options = 0;
  dialog->GetOptions(&options);
  options |= FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR;
  if (kind == L"folder") options |= FOS_PICKFOLDERS | FOS_PATHMUSTEXIST;
  if (kind == L"openMany") options |= FOS_ALLOWMULTISELECT;
  if (save) options |= FOS_OVERWRITEPROMPT;
  dialog->SetOptions(options);
  if (!title.empty()) dialog->SetTitle(title.c_str());
  if (!name.empty()) dialog->SetFileName(name.c_str());

  std::vector<std::wstring> parts;
  for (size_t at = 0; !filter.empty() && at <= filter.size();) {
    const size_t bar = filter.find(L'|', at);
    parts.push_back(filter.substr(at, bar == std::wstring::npos ? bar : bar - at));
    if (bar == std::wstring::npos) break;
    at = bar + 1;
  }
  std::vector<COMDLG_FILTERSPEC> specs;
  for (size_t i = 0; i + 1 < parts.size(); i += 2) {
    specs.push_back({parts[i].c_str(), parts[i + 1].c_str()});
  }
  if (!specs.empty()) {
    dialog->SetFileTypes(static_cast<UINT>(specs.size()), specs.data());
    // the extension is added when it was not typed: "*.zip" gives "zip"
    const std::wstring& first = parts[1];
    const size_t dot = first.find(L'.');
    if (save && dot != std::wstring::npos && first.find_first_of(L"*;", dot) == std::wstring::npos) {
      dialog->SetDefaultExtension(first.substr(dot + 1).c_str());
    }
  }
  if (!folder.empty()) {
    ComPtr<IShellItem> start;
    if (SUCCEEDED(::SHCreateItemFromParsingName(folder.c_str(), nullptr, IID_PPV_ARGS(&start)))) {
      dialog->SetFolder(start.Get());
    }
  }

  hr = dialog->Show(owner);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return S_OK;
  if (FAILED(hr)) return hr;
  if (kind == L"openMany") {
    ComPtr<IFileOpenDialog> open;
    ComPtr<IShellItemArray> items;
    DWORD count = 0;
    if (FAILED(hr = dialog.As(&open)) || FAILED(hr = open->GetResults(&items)) || FAILED(hr = items->GetCount(&count))) return hr;
    for (DWORD i = 0; i < count; ++i) {
      ComPtr<IShellItem> item;
      if (SUCCEEDED(items->GetItemAt(i, &item))) AddPath(item.Get(), out);
    }
    return S_OK;
  }
  ComPtr<IShellItem> item;
  if (FAILED(hr = dialog->GetResult(&item))) return hr;
  return AddPath(item.Get(), out) ? S_OK : E_FAIL;
}

// To the Recycle Bin, never deleted for good: refused when a drive has none.
bool Recycle(HWND owner, const EncodableList& paths) {
  std::wstring from;
  for (const auto& path : paths) {
    const auto* s = std::get_if<std::string>(&path);
    if (s == nullptr || s->empty()) return false;
    from += Wide(*s);
    from.push_back(L'\0');
  }
  if (from.empty()) return true;
  from.push_back(L'\0');
  SHFILEOPSTRUCTW op = {};
  op.hwnd = owner;
  op.wFunc = FO_DELETE;
  op.pFrom = from.c_str();
  op.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_WANTNUKEWARNING | FOF_SILENT;
  return ::SHFileOperationW(&op) == 0 && !op.fAnyOperationsAborted;
}

}  // namespace

void HandleShellCall(
    HWND owner, const flutter::MethodCall<EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  if (call.method_name() == "pick") {
    const auto* args = std::get_if<EncodableMap>(call.arguments());
    EncodableList paths;
    const HRESULT hr = args == nullptr ? E_INVALIDARG : Pick(owner, *args, &paths);
    if (FAILED(hr)) {
      result->Error("dialog", "HRESULT " + std::to_string(hr));
    } else {
      result->Success(EncodableValue(paths));
    }
  } else if (call.method_name() == "recycle") {
    const auto* paths = std::get_if<EncodableList>(call.arguments());
    result->Success(EncodableValue(paths != nullptr && Recycle(owner, *paths)));
  } else {
    result->NotImplemented();
  }
}
