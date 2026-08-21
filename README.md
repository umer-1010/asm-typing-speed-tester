# Typing Speed Tester — x86 Assembly + WPF

A typing speed tester built with **x86 Assembly (MASM)** for the computation engine and **C# WPF** for the graphical interface, demonstrating low-level programming concepts through a practical, interactive application.

The project has two independent parts:

- **GUI application** — a C# WPF frontend calls six functions exported by a 32-bit MASM DLL (`TypingEngine.dll`) via P/Invoke. The assembly DLL handles sentence selection, WPM calculation, accuracy analysis, mistake counting, and performance rating. The WPF frontend handles all UI, input capture, live statistics display, and per-character colour-coded feedback.
- **Console application** — a fully standalone version (`TypingSpeedTester.asm`) written entirely in x86 Assembly using the Irvine32 library, with non-blocking key polling via Win32 `PeekConsoleInput`.

## Features

- **3 Difficulty Levels** — Easy, Medium, and Hard sentence pools (5 sentences each)
- **3 Typing Modes**
  - **Normal Mode** — type the sentence and press Enter when done
  - **Countdown Mode** — 30-second timer with early finish option
  - **Live Speed Test** — strict mode with no backspace; errors highlighted in red instantly
- **Real-Time Statistics** — live WPM, accuracy, character count, and error count update on every keypress
- **Per-Character Visual Feedback** — green (correct), red with background (wrong), cyan cursor highlight
- **Session Best Tracking** — highest WPM and accuracy persisted across retries
- **Performance Rating** — Poor / Average / Good / Excellent based on WPM thresholds

## Architecture

The project is split into two layers connected via P/Invoke:

```
C# WPF (MainWindow.xaml.cs)
    │
    │  managed wrapper methods
    ▼
TypingEngine.cs  (P/Invoke bridge + DllImport declarations)
    │
    │  StdCall, CharSet.Ansi, GCHandle pinning
    ▼
TypingEngine.dll  (32-bit MASM DLL — 6 exported functions)
    │
    ▼
kernel32.dll  (GetTickCount for PRNG seeding)
```

### Exported Assembly Functions

| Function | Signature | Description |
|----------|-----------|-------------|
| `TST_Randomize` | `void()` | Seeds the internal LCG PRNG with system tick count |
| `TST_GetSentence` | `int(difficulty, pBuf, bufLen)` | Copies a random sentence into a caller-owned buffer |
| `TST_CalcWPM` | `int(charCount, elapsedSec)` | Computes WPM as `(chars × 12) / seconds` |
| `TST_CalcAccuracy` | `int(pTyped, pOrig, mode)` | Returns accuracy 0–100 with mode-aware comparison |
| `TST_CountMistakes` | `int(pTyped, pOrig, mode)` | Counts character mismatches, missing, and extra chars |
| `TST_GetRating` | `int(wpm)` | Returns rating tier (0=Poor, 1=Average, 2=Good, 3=Excellent) |

## COAL / Assembly Concepts Demonstrated

- **x86 register management** — EAX, EBX, ECX, EDX, ESI, EDI usage and preservation across calls
- **Win32 API interop** — direct calls to `PeekConsoleInput`, `ReadConsoleInput`, `GetStdHandle`, `FlushConsoleInputBuffer`, `GetTickCount`
- **DLL creation** — building a `.dll` from MASM with `/EXPORT` directives and `DllMain` entry point
- **Calling conventions** — STDCALL parameter passing, stack cleanup, `USES` directive for callee-saved registers
- **Memory addressing** — `LEA` vs `OFFSET` for ASLR-safe address resolution in DLLs
- **Non-blocking I/O** — spinloop with `PeekConsoleInput` for zero-latency key polling (console version)
- **Pseudo-random number generation** — LCG (Linear Congruential Generator) with Knuth constants
- **String operations** — manual null-terminated string length, copy, and character comparison
- **Integer arithmetic** — `MUL`/`DIV` for WPM calculation, `MOD` for sentence wrapping in countdown mode
- **Conditional branching** — nested `CMP`/`JE`/`JMP` dispatch for menus, difficulty, and mode selection

## Project Structure

```
├── ASM_Backend/
│   ├── TypingEngine.asm        # Assembly DLL source (6 exported functions)
│   └── build_dll.bat           # One-click build script for the DLL
│
├── GUI_Frontend/
│   └── TypingSpeedTesterGUI/
│       ├── MainWindow.xaml      # WPF UI (all screens in one file)
│       ├── MainWindow.xaml.cs   # Game logic, timer, per-char rendering
│       ├── TypingEngine.cs      # P/Invoke bridge to the assembly DLL
│       ├── App.xaml / .cs       # WPF application entry point
│       ├── TypingSpeedTesterGUI.csproj
│       └── TypingSpeedTesterGUI.sln
│
├── TypingSpeedTester.asm       # Standalone console version (Irvine32)
├── README.md
├── .gitignore
└── LICENSE
```

## Technologies

| Component | Technology |
|-----------|-----------|
| Assembly backend (DLL) | x86 MASM, `.686`, `flat/stdcall` model, kernel32 |
| Assembly console app | x86 MASM + Irvine32 library |
| GUI frontend | C# / WPF, .NET 8.0, x86 target |
| Build | `ml.exe` (MASM assembler), `link.exe`, `dotnet build` |
| Platform | Windows (32-bit MASM binary requires x86 process host) |

## How to Build and Run

### Prerequisites

- Visual Studio with the **MASM** component installed  
  *(VS Installer → Individual Components → search "MASM" → tick "MS-MACRO Assembler")*
- .NET 8.0 SDK

### Step 1 — Build the Assembly DLL

```
1. Open "x86 Native Tools Command Prompt for VS"
2. cd ASM_Backend
3. build_dll.bat
4. Verify: TypingEngine.dll appears in the folder
```

### Step 2 — Build and Run the WPF App

**Visual Studio:**
1. Open `GUI_Frontend/TypingSpeedTesterGUI/TypingSpeedTesterGUI.sln`
2. Set platform to **x86** (not Any CPU)
3. Press F5

**CLI:**
```
cd GUI_Frontend/TypingSpeedTesterGUI
dotnet run -c Debug
```

### Console Version (Alternative)

The standalone console app can be compiled separately if you have the Irvine32 library:

```
ml /c /coff /Zi TypingSpeedTester.asm
link /subsystem:console /entry:main TypingSpeedTester.obj Irvine32.lib kernel32.lib user32.lib
TypingSpeedTester.exe
```

## Why x86?

`TypingEngine.dll` is a 32-bit PE binary. Windows does not allow a 64-bit process to load a 32-bit DLL. The C# project targets `PlatformTarget=x86` so the WPF host runs as a 32-bit process, enabling successful P/Invoke calls to the assembly DLL.

## Troubleshooting

| Error | Cause | Fix |
|-------|-------|-----|
| `DllNotFoundException` | DLL not in output directory | Copy `TypingEngine.dll` from `ASM_Backend/` to the `bin/` output folder |
| `BadImageFormatException` | C# targeting x64 or AnyCPU | Set platform to x86 in project properties |
| `AccessViolationException` | Buffer too small | Ensure `bufLen >= 256` in `GetSentence` calls |
| `ML.EXE not found` | MASM not installed | Install via VS Installer → Individual Components → MASM |
| `LNK2001 unresolved external` | Missing library path | Run `build_dll.bat` from the VS Native Tools prompt, not plain cmd |

## License

This project is released under the [MIT License](LICENSE).
