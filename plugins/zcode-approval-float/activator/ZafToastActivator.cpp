// ZCode approval float - toast input activator (COM local server).
//
// Why this exists: Windows only gives an app the text typed into a toast's
// <input> when the click is a *background* activation, i.e. when the shell
// calls INotificationActivationCallback::Activate on the CLSID named by the
// AUMID's CustomActivator value. Protocol activation carries the URI alone.
// (Verified 2026-12-02 against a reference implementation, whose activator log
// records "action=send inputs=1 messageLength=6" on this machine.)
//
// Why native and not C#: a managed class registered with
// CoRegisterClassObject registers fine but the shell's activation call never
// reaches it (verified: a minimal C# local server hangs the client while the
// native one returns instantly). So this file is compiled with MSVC at
// registration time; machines without the C++ build tools fall back to the
// reply dialog.
//
// Deliberately small: activation arrives, the URI with the typed text appended
// as &reply=<percent-encoded> is written to the actions directory the hook
// already polls, then the process idles out. It never talks to the hook
// directly, so a dead hook cannot wedge it.

#define UNICODE
#define _UNICODE
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00

#include <windows.h>
#include <shellapi.h>
#include <NotificationActivationCallback.h>

#include <string>

namespace {

// Keep in sync with $script:ZafToastActivatorClsid in toast-engine.ps1.
const CLSID kClsid = {
    0x7c3e1b42, 0x5a6d, 0x4f0e,
    {0x9b, 0x27, 0x2e, 0x4d, 0x8a, 0x6c, 0x1f, 0x35}};

const wchar_t kProtocolPrefix[] = L"zcode-approval-float://";
const wchar_t kInputKey[] = L"reply";
// Kept alive between activations so a click does not pay for a process start.
// The server is idle otherwise; 10 minutes covers a normal work session while
// still letting the process go away when the machine is idle.
const DWORD kDefaultIdleMs = 600000;

std::wstring g_dataDir;
std::wstring g_actionsDir;
std::wstring g_logPath;
UINT_PTR g_idleTimer = 0;
LONG g_sequence = 0;

std::string Utf8(const std::wstring& value) {
  if (value.empty()) return std::string();
  int size = WideCharToMultiByte(CP_UTF8, 0, value.c_str(),
                                 static_cast<int>(value.size()), nullptr, 0,
                                 nullptr, nullptr);
  if (size <= 0) return std::string();
  std::string result(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value.c_str(),
                      static_cast<int>(value.size()), &result[0], size,
                      nullptr, nullptr);
  return result;
}

void Log(const std::wstring& message) {
  if (g_logPath.empty()) return;
  SYSTEMTIME now;
  GetSystemTime(&now);
  wchar_t stamp[64] = {};
  swprintf_s(stamp, L"%04u-%02u-%02uT%02u:%02u:%02u.%03uZ", now.wYear,
             now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond,
             now.wMilliseconds);
  std::string line = std::string("native ") + Utf8(stamp) + " " + Utf8(message) + "\r\n";
  HANDLE file = CreateFileW(g_logPath.c_str(), FILE_APPEND_DATA,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  WriteFile(file, line.data(), static_cast<DWORD>(line.size()), &written, nullptr);
  CloseHandle(file);
}

std::wstring Argument(int argc, wchar_t** argv, const wchar_t* name) {
  for (int i = 1; i + 1 < argc; ++i) {
    if (lstrcmpiW(argv[i], name) == 0) return argv[i + 1];
  }
  return std::wstring();
}

std::string PercentEncode(const std::wstring& value) {
  static const char hex[] = "0123456789ABCDEF";
  std::string source = Utf8(value);
  std::string result;
  result.reserve(source.size() * 3);
  for (size_t i = 0; i < source.size(); ++i) {
    unsigned char ch = static_cast<unsigned char>(source[i]);
    bool plain = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                 (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' ||
                 ch == '.' || ch == '~';
    if (plain) {
      result.push_back(static_cast<char>(ch));
    } else {
      result.push_back('%');
      result.push_back(hex[ch >> 4]);
      result.push_back(hex[ch & 0x0F]);
    }
  }
  return result;
}

std::wstring InputValue(const NOTIFICATION_USER_INPUT_DATA* data, ULONG count) {
  if (data == nullptr) return std::wstring();
  for (ULONG i = 0; i < count; ++i) {
    if (data[i].Key != nullptr && data[i].Value != nullptr &&
        lstrcmpiW(data[i].Key, kInputKey) == 0) {
      return data[i].Value;
    }
  }
  return std::wstring();
}

std::wstring BuildUri(const wchar_t* invokedArgs,
                      const NOTIFICATION_USER_INPUT_DATA* data, ULONG count) {
  std::wstring uri = invokedArgs == nullptr ? L"" : invokedArgs;
  if (uri.empty()) return uri;
  if (uri.rfind(kProtocolPrefix, 0) != 0) {
    uri = std::wstring(kProtocolPrefix) + uri;
  }

  // Only the send button carries text. Everything else here is a bug guard.
  if (uri.find(L"inline=1") == std::wstring::npos) return uri;

  std::wstring text = InputValue(data, count);
  if (text.empty()) return uri;

  std::string encoded = PercentEncode(text);
  uri += L"&reply=";
  uri.append(encoded.begin(), encoded.end());
  return uri;
}

std::wstring QueryParam(const std::wstring& uri, const wchar_t* name) {
  std::wstring key = std::wstring(name) + L"=";
  size_t at = uri.find(key);
  if (at == std::wstring::npos) return std::wstring();
  at += key.size();
  size_t end = uri.find(L'&', at);
  if (end == std::wstring::npos) end = uri.size();
  return uri.substr(at, end - at);
}

// With a CustomActivator registered, the shell routes *every* toast activation
// here - including a click on the notification body. The body carries
// launch="...://open?open=1&session=...", and that click must raise the ZCode
// window, which the protocol handler cannot do because it never runs.
//
// Raising happens here, natively, rather than by starting a helper: spawning
// powershell.exe costs several hundred milliseconds, and that was the visible
// delay between the click and the window coming back. focus-window.ps1 stays
// in the repo for the VBS path used when no activator is registered.
bool IsZCodeProcess(HWND hwnd) {
  DWORD processId = 0;
  GetWindowThreadProcessId(hwnd, &processId);
  if (processId == 0) return false;

  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, processId);
  if (process == nullptr) return false;

  wchar_t path[MAX_PATH * 2] = {};
  DWORD size = static_cast<DWORD>(sizeof(path) / sizeof(path[0]));
  bool ok = QueryFullProcessImageNameW(process, 0, path, &size) != FALSE;
  CloseHandle(process);
  if (!ok) return false;

  std::wstring full(path);
  size_t slash = full.find_last_of(L"\\/");
  std::wstring exe = (slash == std::wstring::npos) ? full : full.substr(slash + 1);
  return _wcsicmp(exe.c_str(), L"ZCode.exe") == 0;
}

struct WindowSearch {
  HWND visible = nullptr;
  HWND any = nullptr;
};

BOOL CALLBACK CollectZCodeWindows(HWND hwnd, LPARAM param) {
  WindowSearch* search = reinterpret_cast<WindowSearch*>(param);
  wchar_t cls[64] = {};
  GetClassNameW(hwnd, cls, 64);
  if (lstrcmpiW(cls, L"Chrome_WidgetWin_1") != 0) return TRUE;
  if (GetWindowTextLengthW(hwnd) == 0) return TRUE;
  if (!IsZCodeProcess(hwnd)) return TRUE;

  if (search->any == nullptr) search->any = hwnd;
  if (IsWindowVisible(hwnd) && search->visible == nullptr) search->visible = hwnd;
  return TRUE;
}

// Visible AND not minimized AND foreground. A minimized or hidden window is
// still "visible" to IsWindowVisible and can still be the foreground window,
// so those two checks alone report success while nothing changed on screen.
bool IsRaised(HWND hwnd) {
  return IsWindowVisible(hwnd) != FALSE && IsIconic(hwnd) == FALSE &&
         GetForegroundWindow() == hwnd;
}

bool WaitRaised(HWND hwnd, DWORD timeoutMs) {
  DWORD waited = 0;
  while (waited < timeoutMs) {
    if (IsRaised(hwnd)) return true;
    Sleep(30);
    waited += 30;
  }
  return IsRaised(hwnd);
}

void AppendFocusLog(bool ok, const std::wstring& session, HWND hwnd) {
  std::wstring path = g_dataDir + L"\\focus.log";
  SYSTEMTIME now;
  GetLocalTime(&now);
  wchar_t stamp[64] = {};
  swprintf_s(stamp, L"%04u-%02u-%02uT%02u:%02u:%02u.%03u",
             now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute,
             now.wSecond, now.wMilliseconds);
  std::wstring line = std::wstring(L"{\"ts\":\"") + stamp +
                      L"\",\"event\":\"focused\",\"source\":\"native\",\"ok\":" +
                      (ok ? L"true" : L"false") + L",\"hwnd\":" +
                      std::to_wstring(reinterpret_cast<intptr_t>(hwnd)) +
                      L",\"session\":\"" + session + L"\"}\r\n";
  std::string body = Utf8(line);
  HANDLE file = CreateFileW(path.c_str(), FILE_APPEND_DATA,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  DWORD written = 0;
  WriteFile(file, body.data(), static_cast<DWORD>(body.size()), &written, nullptr);
  CloseHandle(file);
}

void FocusZCodeWindow(const std::wstring& uri) {
  // Session ids are {A-Z a-z 0-9 - _}; anything else is dropped so the value
  // cannot break the log line.
  std::wstring session;
  std::wstring raw = QueryParam(uri, L"session");
  for (size_t i = 0; i < raw.size(); ++i) {
    wchar_t ch = raw[i];
    bool safe = (ch >= L'a' && ch <= L'z') || (ch >= L'A' && ch <= L'Z') ||
                (ch >= L'0' && ch <= L'9') || ch == L'-' || ch == L'_';
    if (safe) session.push_back(ch);
  }

  WindowSearch search;
  EnumWindows(CollectZCodeWindows, reinterpret_cast<LPARAM>(&search));
  HWND target = search.visible != nullptr ? search.visible : search.any;
  if (target == nullptr) {
    Log(L"focus: no zcode window");
    AppendFocusLog(false, session, nullptr);
    return;
  }

  DWORD started = GetTickCount();

  if (IsIconic(target)) {
    ShowWindow(target, SW_RESTORE);
    // Poll instead of a fixed sleep: restoring usually lands in 10-30 ms, and
    // the click-to-window delay is the whole point here.
    for (int waited = 0; waited < 200 && IsIconic(target); waited += 10) Sleep(10);
  }
  if (!IsWindowVisible(target)) {
    ShowWindow(target, SW_SHOW);
    for (int waited = 0; waited < 100 && !IsWindowVisible(target); waited += 10) Sleep(10);
    if (!IsWindowVisible(target)) {
      SetWindowPos(target, HWND_TOP, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
      for (int waited = 0; waited < 100 && !IsWindowVisible(target); waited += 10) Sleep(10);
    }
  }
  // Top of the non-topmost band: a fullscreen video stays painted above us
  // otherwise, even after the foreground moved.
  SetWindowPos(target, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);

  bool raised = false;
  SetForegroundWindow(target);
  raised = WaitRaised(target, 300);

  if (!raised) {
    // A synthetic ALT tap releases the foreground lock.
    keybd_event(VK_MENU, 0, 0, 0);
    Sleep(20);
    keybd_event(VK_MENU, 0, KEYEVENTF_KEYUP, 0);
    SetForegroundWindow(target);
    raised = WaitRaised(target, 300);
  }

  if (!raised) {
    DWORD foregroundPid = 0;
    HWND foreground = GetForegroundWindow();
    DWORD foregroundThread = GetWindowThreadProcessId(foreground, &foregroundPid);
    DWORD selfThread = GetCurrentThreadId();
    if (foregroundThread != 0 && foregroundThread != selfThread) {
      AttachThreadInput(foregroundThread, selfThread, TRUE);
      BringWindowToTop(target);
      SetForegroundWindow(target);
      AttachThreadInput(foregroundThread, selfThread, FALSE);
      raised = WaitRaised(target, 300);
    }
  }

  if (!raised) {
    SwitchToThisWindow(target, TRUE);
    raised = WaitRaised(target, 500);
  }

  AppendFocusLog(raised, session, target);
  Log(L"focus: " + std::wstring(raised ? L"raised" : L"failed") + L" in " +
      std::to_wstring(GetTickCount() - started) + L"ms session=" + session);
}

bool RecordAction(const std::wstring& uri) {
  if (uri.empty()) {
    Log(L"activate: empty uri");
    return false;
  }
  if (!CreateDirectoryW(g_dataDir.c_str(), nullptr) &&
      GetLastError() != ERROR_ALREADY_EXISTS) {
    Log(L"record-failed: cannot create data dir");
    return false;
  }
  if (!CreateDirectoryW(g_actionsDir.c_str(), nullptr) &&
      GetLastError() != ERROR_ALREADY_EXISTS) {
    Log(L"record-failed: cannot create actions dir");
    return false;
  }

  // Percent-encoded text keeps the body ASCII, so the hook can read it back
  // without guessing an encoding.
  std::wstring name = std::to_wstring(GetTickCount64()) + L"-" +
                      std::to_wstring(InterlockedIncrement(&g_sequence)) + L".url";
  std::wstring path = g_actionsDir + L"\\" + name;
  std::string body = Utf8(uri);

  HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                            CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    Log(L"record-failed: CreateFile error=" + std::to_wstring(GetLastError()));
    return false;
  }
  DWORD written = 0;
  BOOL ok = WriteFile(file, body.data(), static_cast<DWORD>(body.size()),
                      &written, nullptr);
  CloseHandle(file);
  if (!ok || written != body.size()) {
    DeleteFileW(path.c_str());
    Log(L"record-failed: WriteFile");
    return false;
  }
  Log(L"recorded chars=" + std::to_wstring(body.size()));
  return true;
}

class Callback final : public INotificationActivationCallback {
 public:
  Callback() : refs_(1) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    if (riid == IID_IUnknown || riid == IID_INotificationActivationCallback) {
      *out = static_cast<INotificationActivationCallback*>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&refs_));
  }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG refs = static_cast<ULONG>(InterlockedDecrement(&refs_));
    if (refs == 0) delete this;
    return refs;
  }

  HRESULT STDMETHODCALLTYPE Activate(LPCWSTR appUserModelId, LPCWSTR invokedArgs,
                                     const NOTIFICATION_USER_INPUT_DATA* data,
                                     ULONG count) override {
    // Activation arrives impersonating the shell; write as this user.
    CoRevertToSelf();
    UNREFERENCED_PARAMETER(appUserModelId);
    Log(L"activate inputs=" + std::to_wstring(count));
    std::wstring uri = BuildUri(invokedArgs, data, count);
    if (uri.find(L"open=1") != std::wstring::npos) FocusZCodeWindow(uri);
    if (!RecordAction(uri)) {
      return E_UNEXPECTED;
    }
    if (g_idleTimer != 0) KillTimer(nullptr, g_idleTimer);
    g_idleTimer = SetTimer(nullptr, 0, kDefaultIdleMs, nullptr);
    return S_OK;
  }

 private:
  LONG refs_;
};

class Factory final : public IClassFactory {
 public:
  Factory() : refs_(1) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** out) override {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    if (riid == IID_IUnknown || riid == IID_IClassFactory) {
      *out = static_cast<IClassFactory*>(this);
      AddRef();
      return S_OK;
    }
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&refs_));
  }

  ULONG STDMETHODCALLTYPE Release() override {
    ULONG refs = static_cast<ULONG>(InterlockedDecrement(&refs_));
    if (refs == 0) delete this;
    return refs;
  }

  HRESULT STDMETHODCALLTYPE CreateInstance(IUnknown* outer, REFIID riid,
                                           void** out) override {
    if (out == nullptr) return E_POINTER;
    *out = nullptr;
    if (outer != nullptr) return CLASS_E_NOAGGREGATION;
    Callback* callback = new (std::nothrow) Callback();
    if (callback == nullptr) return E_OUTOFMEMORY;
    HRESULT hr = callback->QueryInterface(riid, out);
    callback->Release();
    return hr;
  }

  HRESULT STDMETHODCALLTYPE LockServer(BOOL lock) override {
    return S_OK;
  }

 private:
  LONG refs_;
};

}  // namespace

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
  int argc = 0;
  wchar_t** argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (argv == nullptr) return 2;

  g_dataDir = Argument(argc, argv, L"-DataDir");
  std::wstring selfTest = Argument(argc, argv, L"-SelfTest");
  std::wstring selfTestToken = Argument(argc, argv, L"-SelfTestToken");
  std::wstring selfTestOpen = Argument(argc, argv, L"-SelfTestOpen");
  LocalFree(argv);

  if (g_dataDir.empty()) return 2;
  g_actionsDir = g_dataDir + L"\\actions";
  g_logPath = g_dataDir + L"\\activator.log";

  if (!selfTestOpen.empty()) {
    // Mirrors Activate() for a body click, without COM: focus, then record.
    std::wstring uri = selfTestOpen;
    if (uri.rfind(kProtocolPrefix, 0) != 0) uri = std::wstring(kProtocolPrefix) + uri;
    FocusZCodeWindow(uri);
    RecordAction(uri);
    return 0;
  }

  if (!selfTest.empty()) {
    // Same path as a real click, without COM: used by tools\toast-test.ps1.
    if (selfTestToken.empty()) selfTestToken = L"selftest";
    NOTIFICATION_USER_INPUT_DATA sample[1] = {};
    sample[0].Key = const_cast<LPWSTR>(kInputKey);
    sample[0].Value = const_cast<LPWSTR>(selfTest.c_str());
    std::wstring args = L"zcode-approval-float://reply?token=" + selfTestToken + L"&inline=1";
    RecordAction(BuildUri(args.c_str(), sample, 1));
    return 0;
  }

  Log(L"main-start");

  HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  Log(L"co-initialize hr=" + std::to_wstring(static_cast<unsigned long>(hr)));

  hr = CoInitializeSecurity(nullptr, -1, nullptr, nullptr,
                            RPC_C_AUTHN_LEVEL_DEFAULT,
                            RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, EOAC_NONE,
                            nullptr);
  Log(L"co-initialize-security hr=" + std::to_wstring(static_cast<unsigned long>(hr)));

  Factory* factory = new (std::nothrow) Factory();
  if (factory == nullptr) {
    CoUninitialize();
    return 6;
  }

  DWORD cookie = 0;
  hr = CoRegisterClassObject(kClsid, factory, CLSCTX_LOCAL_SERVER,
                             REGCLS_MULTIPLEUSE, &cookie);
  Log(L"register-class hr=" + std::to_wstring(static_cast<unsigned long>(hr)));
  if (FAILED(hr)) {
    factory->Release();
    CoUninitialize();
    return 3;
  }

  // Idle out instead of lingering forever; every activation restarts the timer.
  g_idleTimer = SetTimer(nullptr, 0, kDefaultIdleMs, nullptr);

  MSG message = {};
  BOOL result = 0;
  while ((result = GetMessageW(&message, nullptr, 0, 0)) > 0) {
    if (message.hwnd == nullptr && message.message == WM_TIMER) break;
    TranslateMessage(&message);
    DispatchMessageW(&message);
  }

  if (g_idleTimer != 0) KillTimer(nullptr, g_idleTimer);
  CoRevokeClassObject(cookie);
  factory->Release();
  Log(L"server-exit");
  CoUninitialize();
  return result < 0 ? 7 : 0;
}
