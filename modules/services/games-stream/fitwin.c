/* fitwin.exe <command line>: run a program and look after the windows it opens
   on the 640x480 screen, where no window manager does it. Exits with the program.

   - The Blasters open Windows help books (the red book in Math Blaster) in a
     window that sticks out to the right, so its close button is out of reach.
     Windows with a title bar are moved and shrunk to fit.
   - Some JumpStart programs show a splash screen and start the real game as a
     second program, whose window ends up behind the splash. A big window from
     another process is brought to the front once, when it appears.
   - Programs that play MIDI music use the first synthesizer Windows lists. With
     several games open there are several, one per game. KIDS_SYNTH names this
     game's own, and it is made the default for this Wine prefix.

   The built copy sits with the program's files (files/<id>/cd/FITWIN.EXE):
   i686-w64-mingw32-gcc -O2 -mwindows -static -o FITWIN.EXE fitwin.c -lwinmm */
#include <windows.h>
#include <mmsystem.h>
#include <stdio.h>
#include <string.h>

static DWORD child;
static HWND raised[64];
static int n_raised;

static BOOL CALLBACK look(HWND w, LPARAM unused) {
  RECT r;
  DWORD pid;
  int i, cx, cy;
  int W = GetSystemMetrics(SM_CXSCREEN), H = GetSystemMetrics(SM_CYSCREEN);
  LONG style = GetWindowLongA(w, GWL_STYLE), frame = WS_VISIBLE | WS_CAPTION | WS_SYSMENU;
  if (!(style & WS_VISIBLE) || (style & (WS_MINIMIZE | WS_MAXIMIZE)) || !GetWindowRect(w, &r)) return TRUE;

  if ((style & frame) == frame && (r.right > W || r.bottom > H || r.left < 0 || r.top < 0)) {
    cx = min(r.right - r.left, W);
    cy = min(r.bottom - r.top, H);
    SetWindowPos(w, 0, max(0, min(r.left, W - cx)), max(0, min(r.top, H - cy)), cx, cy,
                 SWP_NOZORDER | SWP_NOACTIVATE);
  }

  GetWindowThreadProcessId(w, &pid);
  if (pid == child || r.right - r.left < W * 3 / 4 || r.bottom - r.top < H * 3 / 4) return TRUE;
  if (w == GetDesktopWindow() || w == GetShellWindow()) return TRUE;
  for (i = 0; i < n_raised; i++) if (raised[i] == w) return TRUE;
  if (n_raised < 64) raised[n_raised++] = w;
  SetWindowPos(w, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
  SetForegroundWindow(w);
  return TRUE;
}

static void pick_synth(void) {
  char want[64], val[16];
  MIDIOUTCAPSA caps;
  HKEY key;
  UINT i;
  DWORD zero = 0, got = GetEnvironmentVariableA("KIDS_SYNTH", want, sizeof want);
  if (!got || got >= sizeof want) return;
  for (i = 0; i < midiOutGetNumDevs(); i++) {
    if (midiOutGetDevCapsA(i, &caps, sizeof caps) || !strstr(caps.szPname, want)) continue;
    if (RegCreateKeyA(HKEY_CURRENT_USER, "Software\\Microsoft\\Windows\\CurrentVersion\\Multimedia\\MIDIMap", &key)) return;
    snprintf(val, sizeof val, "#%u", i);
    RegSetValueExA(key, "CurrentInstrument", 0, REG_SZ, (BYTE *)val, strlen(val) + 1);
    RegSetValueExA(key, "UseScheme", 0, REG_DWORD, (BYTE *)&zero, sizeof zero);
    RegCloseKey(key);
    return;
  }
}

int WINAPI WinMain(HINSTANCE a, HINSTANCE b, LPSTR cmd, int show) {
  STARTUPINFOA si = { sizeof si };
  PROCESS_INFORMATION pi;
  pick_synth();
  if (!CreateProcessA(0, cmd, 0, 0, FALSE, 0, 0, 0, &si, &pi)) return 1;
  child = pi.dwProcessId;
  while (WaitForSingleObject(pi.hProcess, 400) == WAIT_TIMEOUT) EnumWindows(look, 0);
  return 0;
}
