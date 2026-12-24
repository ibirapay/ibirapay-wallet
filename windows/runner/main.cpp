#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shlobj.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

// One till per user: two copies would fight over the SQLite file and the Spark storage dir, and those live under
// %APPDATA%\IBIRAPAY\IBIRAPAY Carteira, shared by every session of the same account (a "Local\" mutex only covers one session) and by
// an "as administrator" copy of the same account. So the lock is a file in that very folder, opened with no sharing and kept
// open until the process exits (the system closes it, even after a crash). Company and product are the Runner.rc names, which is
// where path_provider puts the app data.
enum class Lock { kAcquired, kOtherCopy, kFailed };

static Lock AcquireSingleInstanceLock() {
  PWSTR roaming = nullptr;
  if (FAILED(::SHGetKnownFolderPath(FOLDERID_RoamingAppData, KF_FLAG_CREATE, nullptr, &roaming))) {
    return Lock::kFailed;
  }
  std::wstring dir = std::wstring(roaming) + L"\\IBIRAPAY";
  ::CoTaskMemFree(roaming);
  for (int level = 0; level < 2; ++level) {
    if (!::CreateDirectoryW(dir.c_str(), nullptr) && ::GetLastError() != ERROR_ALREADY_EXISTS) {
      return Lock::kFailed;
    }
    if (level == 0) dir += L"\\IBIRAPAY Carteira";
  }
  const std::wstring path = dir + L"\\.single-instance.lock";
  // dwShareMode 0: a second open fails with a sharing violation for as long as this handle lives. Deliberately never closed.
  HANDLE h = ::CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE, 0, nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h != INVALID_HANDLE_VALUE) return Lock::kAcquired;
  const DWORD err = ::GetLastError();
  return (err == ERROR_SHARING_VIOLATION || err == ERROR_LOCK_VIOLATION) ? Lock::kOtherCopy : Lock::kFailed;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  switch (AcquireSingleInstanceLock()) {
    case Lock::kAcquired:
      // Only for the installer: Inno Setup's AppMutex looks for this name to ask the user to close a running till. The lock
      // above is what keeps a second copy out. The handle lives until the process exits.
      ::CreateMutexW(nullptr, FALSE, L"Local\\com.ibirapay.wallet.single-instance");
      break;
    case Lock::kOtherCopy: {
      // Raise the other copy when it is in this session (FindWindow does not see other sessions).
      HWND other = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"IBIRAPAY Carteira");
      if (other != nullptr) {
        // Only undo a minimize: SW_RESTORE on a maximized window would shrink it back to its normal size.
        if (::IsIconic(other)) ::ShowWindow(other, SW_RESTORE);
        ::SetForegroundWindow(other);
      } else {
        ::MessageBoxW(nullptr, L"O IBIRAPAY Carteira j\u00e1 est\u00e1 aberto neste usu\u00e1rio (em outra sess\u00e3o do Windows).",
                      L"IBIRAPAY Carteira", MB_OK | MB_ICONINFORMATION);
      }
      return 0;
    }
    case Lock::kFailed:
      // Fail closed: without the lock a second copy could open the same database and wallet.
      ::MessageBoxW(nullptr, L"N\u00e3o foi poss\u00edvel travar a pasta de dados do IBIRAPAY Carteira. O aplicativo n\u00e3o ser\u00e1 aberto.",
                    L"IBIRAPAY Carteira", MB_OK | MB_ICONERROR);
      return 1;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(480, 700);
  if (!window.Create(L"IBIRAPAY Carteira", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
