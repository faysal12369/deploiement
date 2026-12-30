// Tells the user that a long operation has finished while the window is not in front: its taskbar button flashes
// until the window is shown again, with the Windows sound of the outcome. Asked 26/11/2026: "in Déploiement I don't
// see when the deployment is finished or not". By dart:ffi on user32, no plugin (so no Windows developer mode).
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _FlashInfo extends Struct {
  @Uint32()
  external int cbSize;
  @IntPtr()
  external int hwnd;
  @Uint32()
  external int dwFlags;
  @Uint32()
  external int uCount;
  @Uint32()
  external int dwTimeout;
}

typedef _FindC = IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>);
typedef _FindD = int Function(int, int, Pointer<Utf16>, Pointer<Utf16>);
typedef _PidC = Uint32 Function(IntPtr, Pointer<Uint32>);
typedef _PidD = int Function(int, Pointer<Uint32>);
typedef _ForegroundC = IntPtr Function();
typedef _ForegroundD = int Function();
typedef _FlashC = Int32 Function(Pointer<_FlashInfo>);
typedef _FlashD = int Function(Pointer<_FlashInfo>);
typedef _BeepC = Int32 Function(Uint32);
typedef _BeepD = int Function(int);

const _flashAll = 0x3; // FLASHW_ALL: the caption and the taskbar button
const _flashUntilFront = 0xC; // FLASHW_TIMERNOFG: until the window comes to the front
const _soundOk = 0x40; // MB_ICONASTERISK
const _soundError = 0x10; // MB_ICONHAND

class Attention {
  /// Off in the tests of the screens.
  static bool enabled = true;

  static final _user = DynamicLibrary.open('user32.dll');
  static final _find = _user.lookupFunction<_FindC, _FindD>('FindWindowExW');
  static final _pid = _user.lookupFunction<_PidC, _PidD>('GetWindowThreadProcessId');
  static final _foreground = _user.lookupFunction<_ForegroundC, _ForegroundD>('GetForegroundWindow');
  static final _flash = _user.lookupFunction<_FlashC, _FlashD>('FlashWindowEx');
  static final _beep = _user.lookupFunction<_BeepC, _BeepD>('MessageBeep');

  /// Nothing happens when the window of the app is already in front (the user sees the end on the screen).
  static void call({required bool ok}) {
    if (!enabled || !Platform.isWindows) return;
    try {
      final hwnd = _ownWindow();
      if (hwnd == 0 || _foreground() == hwnd) return;
      final info = calloc<_FlashInfo>();
      try {
        info.ref
          ..cbSize = sizeOf<_FlashInfo>()
          ..hwnd = hwnd
          ..dwFlags = _flashAll | _flashUntilFront
          ..uCount = 0
          ..dwTimeout = 0;
        _flash(info);
      } finally {
        calloc.free(info);
      }
      _beep(ok ? _soundOk : _soundError);
    } catch (_) {
      // a missing call of Windows never stops what finished
    }
  }

  static int _ownWindow() => windowOf(pid);

  /// The main window of a Déploiement process (the Flutter runner's class); 0 when it has none (tests).
  static int windowOf(int processId) {
    final cls = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final owner = calloc<Uint32>();
    try {
      var h = 0;
      while (true) {
        h = _find(0, h, cls, nullptr);
        if (h == 0) return 0;
        _pid(h, owner);
        if (owner.value == processId) return h;
      }
    } finally {
      calloc.free(cls);
      calloc.free(owner);
    }
  }
}
