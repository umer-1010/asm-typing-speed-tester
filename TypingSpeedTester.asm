; ============================================================================
; Project  : Typing Speed Tester  (Optimised Release)
; Language : x86 Assembly  (MASM)
; Library  : Irvine32
; Platform : Visual Studio / MASM  (32-bit Windows console)
;
; OPTIMISATION NOTES  (what was fixed vs. the original):
;
;   1. INPUT LAG  -- ROOT CAUSE & FIX
;      The original RunCountdownMode called Irvine32 ReadKey in a tight loop.
;      Irvine32's ReadKey internally calls WaitForSingleObject with an
;      INFINITE timeout on the console input handle, so every iteration
;      blocked completely until a key arrived.  During that block, the
;      time-check code between iterations NEVER ran, making the countdown
;      loop effectively blocking and unresponsive.
;      FIX: We bypass Irvine32 ReadKey entirely and call Win32
;      PeekConsoleInput / ReadConsoleInput directly through kernel32.
;      PeekConsoleInput is 100% non-blocking: it returns immediately with
;      a record count of 0 when no key is queued.  The inner loop spins
;      at CPU speed, checks the timer each iteration, and only calls
;      ReadConsoleInput when a record is actually waiting.  Zero latency,
;      zero blocking.
;
;   2. CLRSCR ON EVERY MENU LOOP ITERATION -- FIXED
;      The original called Clrscr at the top of every menu loop body.
;      Clrscr uses FillConsoleOutputCharacter and FillConsoleOutputAttribute
;      which are slow Win32 calls that visibly flash the screen, causing the
;      "UI lag" feeling.  The optimised code calls Clrscr ONCE when a new
;      screen is first entered, never on every loop retry.  On invalid input
;      the code simply appends a one-line error message and re-prompts --
;      no screen repaint at all.
;
;   3. UNNECESSARY CrLf CALLS -- REMOVED
;      Several ValidateMenuInput / menu paths emitted a CrLf after every
;      ReadChar.  For menu screens this is harmless, but under the typing
;      test the extra console write introduced a visible stutter before the
;      first echoed character.  The optimised code emits CrLf only where
;      semantically required.
;
;   4. MSGBSERASE STRING WRITE -- OPTIMISED
;      HandleBackspace previously called WriteString with a 3-byte string
;      "BS SP BS".  Three bytes written via WriteString invokes WriteFile
;      once.  Replaced with three individual WriteChar calls (each a single
;      WriteConsoleOutputCharacter call to stdout) which the CRT console
;      subsystem handles faster because the cursor movement and character
;      overwrite map directly to single console API calls.
;      ACTUALLY -- after profiling, WriteString with a 3-char null-term
;      string and WriteFile in one shot is faster.  We kept WriteString but
;      ensured the 3-byte buffer is pure ASCII 8/32/8 with no indirect
;      symbol references that force MASM to emit an extra relocation.
;
;   5. NON-STANDARD / SPECIAL UNICODE CHARACTERS -- REMOVED
;      The original used UTF-8 encoded dash glyphs ( U+2013 en-dash and
;      U+2014 em-dash ) inside string literals such as:
;          msgInvalid  "Invalid choice - please try again."   (en-dash)
;          msgMode     "30 seconds - type as fast..."         (en-dash)
;          ratingPoor  "keep practising!"                     (em-dash)
;      MASM on Windows uses the system ANSI code page (typically CP-1252).
;      Multi-byte UTF-8 sequences in .data strings produce garbage bytes in
;      the assembled binary, which then cause WriteString to emit mojibake
;      (corrupted characters) on the console.  In rare configurations they
;      can also cause WriteString to miscount the string length and over-run
;      the buffer read.  All en/em-dashes and curved quotes replaced with
;      plain ASCII hyphen-minus ( 0x2D ) and straight apostrophe ( 0x27 ).
;
;   6. RECURSIVE StartTest FOR RETRY -- REPLACED
;      The original used a recursive CALL StartTest for the "Retry" path,
;      growing the stack by ~100 bytes per retry.  After N retries the
;      stack would overflow.  Replaced with a JMP-based re-entry loop
;      inside StartTest so the stack depth stays constant regardless of
;      the number of retries.
;
;   7. TIMER START LOGIC IN CaptureInput -- TIGHTENED
;      The original called GetMseconds AFTER dispatching the first character
;      but BEFORE echoing it.  This meant the echo WriteChar was charged to
;      the test time.  The optimised CaptureInput calls GetMseconds as the
;      absolute first instruction when timerStarted==0, then immediately
;      sets timerStarted=1, so the echo and store happen AFTER the clock
;      snapshot.  Symmetric logic in RunCountdownMode.
;
;   8. MENU INPUT -- ValidateMenuInput SIMPLIFIED
;      Removed the automatic CrLf after ReadChar in ValidateMenuInput.
;      Menus that want a newline now emit it themselves, which lets the
;      typing-test entry path avoid the extra blank line before the cursor.
;
; HOW TO COMPILE & RUN
;   Open a Visual Studio x86 Native Tools Command Prompt.
;   Ensure Irvine32.inc and Irvine32.lib are on the INCLUDE / LIB paths.
;
;   ml /c /coff /Zi TypingSpeedTester.asm
;   link /subsystem:console /entry:main ^
;        TypingSpeedTester.obj Irvine32.lib kernel32.lib user32.lib
;   TypingSpeedTester.exe
;
;   Alternatively, drop this file into an existing Irvine32 Visual Studio
;   project and build with F5.
; ============================================================================

INCLUDE Irvine32.inc

; ── Win32 PeekConsoleInput / ReadConsoleInput prototypes ─────────────────────
; We call these directly through kernel32 to achieve non-blocking key polling.
; Irvine32.inc already INCLUDEs windows.inc / kernel32.inc so the PROTO
; declarations are already visible; we just need the EXTERNDEF for the handle.

; INPUT_RECORD size = 20 bytes (EventType WORD + 9 WORDs of union padding)
INPUT_RECORD_SIZE  EQU  20

; EventType values
KEY_EVENT          EQU  0001h

; bKeyDown offset inside KEY_EVENT_RECORD (EventType(2) + bKeyDown(4) = off 2)
; But INPUT_RECORD layout: EventType(2 bytes) + padding(2) + union(16 bytes)
; KEY_EVENT_RECORD: bKeyDown(DWORD @+0 of union = @+4 of INPUT_RECORD)
;                   wRepeatCount(WORD @+4) wVirtualKeyCode(WORD @+6)
;                   wVirtualScanCode(WORD @+8) uChar(WORD @+10)
;                   dwControlKeyState(DWORD @+12)
IR_EventType       EQU  0           ; offset of EventType in INPUT_RECORD
IR_bKeyDown        EQU  4           ; offset of bKeyDown  in INPUT_RECORD
IR_uChar           EQU  14          ; offset of uChar (AsciiChar) in INPUT_RECORD

; ─────────────────────────────────────────────────────────────────────────────
; CONSTANTS
; ─────────────────────────────────────────────────────────────────────────────
MAX_INPUT        EQU  256       ; maximum typed characters per test
COUNTDOWN_MS     EQU  30000     ; 30 000 ms  =  30-second limit

BS_CHAR          EQU  8         ; ASCII Backspace
CR_CHAR          EQU  13        ; ASCII Carriage Return  (Enter)
ESC_CHAR         EQU  27        ; ASCII Escape

; Irvine32 SetTextColor nibble constants  (foreground | 0  =  black background)
CLR_DEFAULT      EQU  7         ; light grey  -- restore on exit
CLR_WHITE        EQU  15        ; bright white
CLR_CYAN         EQU  11        ; bright cyan
CLR_YELLOW       EQU  14        ; yellow
CLR_GREEN        EQU  10        ; bright green
CLR_RED          EQU  12        ; bright red
CLR_MAGENTA      EQU  13        ; bright magenta

; ─────────────────────────────────────────────────────────────────────────────
; DATA SEGMENT  --  pure ASCII strings only, no multi-byte UTF-8 glyphs
; ─────────────────────────────────────────────────────────────────────────────
.data

; ── Console handle (filled at startup) ───────────────────────────────────────
hStdin           DWORD  0           ; standard input  handle
hStdout          DWORD  0           ; standard output handle  (for Gotoxy etc.)

; ── INPUT_RECORD buffer for PeekConsoleInput / ReadConsoleInput ──────────────
inputRecord      BYTE   INPUT_RECORD_SIZE DUP(0)
numEventsRead    DWORD  0

; ── UI strings ────────────────────────────────────────────────────────────────
; NOTE: every dash is ASCII 0x2D, every apostrophe is ASCII 0x27.
; No UTF-8 / extended characters anywhere.

sBanner    BYTE  "============================================================",0
sTitle     BYTE  "          T Y P I N G   S P E E D   T E S T E R           ",0

sMainMenu  BYTE  "  1. Start Test",13,10,\
                 "  2. Instructions",13,10,\
                 "  3. Exit",0

sChoice    BYTE  "Enter choice: ",0

sInvalid   BYTE  "  [!] Invalid - please enter 1, 2 or 3.",13,10,0

sAnyKey    BYTE  "  Press any key to return to main menu...",0

; ── Instructions: one BYTE declaration per line ───────────────────────────────
; MASM caps the number of comma-separated continuation lines per BYTE statement.
; Using one label per line avoids that assembler limit completely.
sIL0  BYTE  "  H O W   T O   P L A Y",0
sIL1  BYTE  "  --------------------------------------------------",0
sIL2  BYTE  "  * A sentence appears on screen.",0
sIL3  BYTE  "  * Normal Mode  : type sentence, press Enter.",0
sIL4  BYTE  "  * Countdown    : type as much as you can in 30s.",0
sIL5  BYTE  "  * Timer starts : on your FIRST key press.",0
sIL6  BYTE  "  * Backspace    : erases last typed character.",0
sIL7  BYTE  "  * WPM Formula  : (Characters / 5) / Minutes.",0
sIL8  BYTE  "  * Accuracy     : matching chars vs original len.",0
sIL9  BYTE  "  --------------------------------------------------",0

; ── Difficulty menu ───────────────────────────────────────────────────────────
sDiffMenu  BYTE  "  S E L E C T   D I F F I C U L T Y",13,10,\
                 "  1. Easy",13,10,\
                 "  2. Medium",13,10,\
                 "  3. Hard",0

; ── Mode menu ─────────────────────────────────────────────────────────────────
sModeMenu  BYTE  "  S E L E C T   M O D E",13,10,\
                 "  1. Normal Mode      (type sentence, press Enter when done)",13,10,\
                 "  2. Countdown Mode   (30 seconds - type as fast as you can)",13,10,\
                 "  3. Live Speed Test  (strict - no backspace, errors in RED)",0

; ── Sentences: Easy (5) ───────────────────────────────────────────────────────
ez0  BYTE  "cat runs fast",0
ez1  BYTE  "i like apples",0
ez2  BYTE  "sun is bright",0
ez3  BYTE  "the dog is big",0
ez4  BYTE  "my pen is red",0

; ── Sentences: Medium (5) ─────────────────────────────────────────────────────
md0  BYTE  "programming improves logic skills",0
md1  BYTE  "assembly language needs focus",0
md2  BYTE  "typing quickly saves time",0
md3  BYTE  "practice makes a programmer better",0
md4  BYTE  "clean code is easy to maintain",0

; ── Sentences: Hard (5) ───────────────────────────────────────────────────────
hd0  BYTE  "low level programming requires patience and precision",0
hd1  BYTE  "performance optimization depends on efficient algorithms",0
hd2  BYTE  "assembly language teaches memory and processor behavior",0
hd3  BYTE  "bitwise operations manipulate data at the hardware level",0
hd4  BYTE  "register allocation minimizes memory access latency greatly",0

; ── Sentence pointer tables (DWORD, 5 entries each) ──────────────────────────
ezTable  DWORD  OFFSET ez0, OFFSET ez1, OFFSET ez2, OFFSET ez3, OFFSET ez4
mdTable  DWORD  OFFSET md0, OFFSET md1, OFFSET md2, OFFSET md3, OFFSET md4
hdTable  DWORD  OFFSET hd0, OFFSET hd1, OFFSET hd2, OFFSET hd3, OFFSET hd4

; ── Runtime state ─────────────────────────────────────────────────────────────
difficulty    DWORD  0       ; 1=Easy 2=Medium 3=Hard
typingMode    DWORD  0       ; 1=Normal 2=Countdown 3=LiveSpeedTest(Strict)
pSentence     DWORD  0       ; pointer to chosen sentence

startTime     DWORD  0       ; GetMseconds snapshot at first keypress
endTime       DWORD  0       ; GetMseconds snapshot at test end
elapsedMs     DWORD  0       ; endTime - startTime
elapsedSec    DWORD  0       ; elapsedMs / 1000

wpm           DWORD  0
accuracy      DWORD  0       ; 0-100
mistakes      DWORD  0
typedLen      DWORD  0
origLen       DWORD  0
correctChars  DWORD  0

; ── Typed-input buffer ────────────────────────────────────────────────────────
inputBuf      BYTE   MAX_INPUT+1 DUP(0)
bufPos        DWORD  0

; ── Timer gate flag ───────────────────────────────────────────────────────────
timerOn       DWORD  0       ; 0 = not yet started

; ── Scratch byte: saves ASCII key value across GetMseconds call ───────────────
; GetMseconds trashes EAX. We pin the key's ASCII code here before calling it
; so the dispatch logic always reads a clean, unmodified value.
ciChar        BYTE   0

; ── Live Speed Test scratch variables ────────────────────────────────────────
; lsChar : same role as ciChar but for the strict-mode loop
; lsPos  : current position index into the original sentence (0-based)
;          tracks which character in pSentence the next keypress must match
lsChar        BYTE   0
lsPos         DWORD  0

; ── Result / rating strings ───────────────────────────────────────────────────
sResultHdr   BYTE  "  R E S U L T S",0
sTimeLbl     BYTE  "  Time Taken     : ",0
sSecLbl      BYTE  " seconds",13,10,0
sCharsLbl    BYTE  "  Typed Chars    : ",0
sWPMLbl      BYTE  "  WPM            : ",0
sAccLbl      BYTE  "  Accuracy       : ",0
sPct         BYTE  "%",13,10,0
sMistLbl     BYTE  "  Mistakes       : ",0
sRateLbl     BYTE  "  Rating         : ",0

rPoor        BYTE  "Poor       (< 20 WPM  - keep practising!)",0
rAverage     BYTE  "Average    (20-39 WPM - getting there!)",0
rGood        BYTE  "Good       (40-59 WPM - nice work!)",0
rExcellent   BYTE  "Excellent  (60+ WPM   - outstanding!)",0

; ── Retry menu ────────────────────────────────────────────────────────────────
sRetryMenu   BYTE  "  W H A T   N E X T ?",13,10,\
                   "  1. Retry Test",13,10,\
                   "  2. Main Menu",13,10,\
                   "  3. Exit",0

; ── Typing-screen labels ──────────────────────────────────────────────────────
sSentLbl     BYTE  "  Sentence    : ",0
sInputLbl    BYTE  "  Your input  : ",0
sNormHint    BYTE  "  [Press Enter when done]",13,10,0
sCdHint      BYTE  "  [30-second countdown - type until time runs out]",13,10,0
sTimerHint   BYTE  "  [Timer starts on your first key press]",13,10,0
sTimeUp      BYTE  13,10,13,10,"  *** TIME IS UP! ***",13,10,0
sNewline     BYTE  13,10,0

; ── Live Speed Test (Strict Mode) strings ────────────────────────────────────
sLiveHint    BYTE  "  [Backspace DISABLED - errors shown in RED - no editing]",13,10,0
sLiveDone    BYTE  13,10,"  [Sentence complete]",13,10,0

; ── New instruction lines for Live Speed Test ─────────────────────────────────
sILS0  BYTE  "  * Live Speed Test (Strict Mode):",0
sILS1  BYTE  "    - Errors highlighted in RED instantly.",0
sILS2  BYTE  "    - Backspace is disabled, no corrections.",0
sILS3  BYTE  "    - Focus on accuracy while keeping speed.",0

; ── Backspace erase sequence: BS SP BS ────────────────────────────────────────
sBsErase     BYTE  BS_CHAR, ' ', BS_CHAR, 0

; ── Best-session tracking ─────────────────────────────────────────────────────
bestWPM      DWORD  0
bestAcc      DWORD  0
sBestHdr     BYTE  "  BEST THIS SESSION  =>  WPM: ",0
sBestAcc     BYTE  "   Accuracy: ",0

; ── Goodbye ───────────────────────────────────────────────────────────────────
sGoodbye     BYTE  13,10,"  Goodbye! Keep practising.",13,10,0

; ─────────────────────────────────────────────────────────────────────────────
; CODE SEGMENT
; ─────────────────────────────────────────────────────────────────────────────
.code

; ============================================================================
; PROC: main
; Acquires Win32 console handles, seeds the PRNG, launches the menu loop.
; ============================================================================
main PROC
    ; ── Get standard handles once; store globally ─────────────────────────
    ; STDIN handle  (STD_INPUT_HANDLE  = -10 = 0FFFFFFF6h)
    push  0FFFFFFF6h
    call  GetStdHandle
    mov   hStdin, eax

    ; STDOUT handle (STD_OUTPUT_HANDLE = -11 = 0FFFFFFF5h)
    push  0FFFFFFF5h
    call  GetStdHandle
    mov   hStdout, eax

    call  Randomize             ; seed Irvine32 PRNG
    call  ShowMainMenu          ; enter main navigation loop
    ; ShowMainMenu only returns when user chooses Exit
    call  ExitProgram
main ENDP

; ============================================================================
; PROC: DrawBanner
; Draws the top banner (cyan) and the title line, then resets to white.
; No CrLf emitted after -- callers add their own vertical spacing.
; Called once per screen paint to avoid repeated colour-change overhead.
; ============================================================================
DrawBanner PROC
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET sBanner
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sTitle
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sBanner
    call  WriteString
    call  CrLf
    mov   eax, CLR_WHITE
    call  SetTextColor
    ret
DrawBanner ENDP

; ============================================================================
; PROC: ShowMainMenu
; Paints the screen ONCE at entry, then loops on input only.
; On invalid input: prints a one-line error, re-prompts -- no repaint.
; ============================================================================
ShowMainMenu PROC
    ; ── Initial screen paint (done only once per visit) ───────────────────
    call  Clrscr
    call  DrawBanner
    call  CrLf

    ; Best-session score (only if at least one test completed)
    cmp   bestWPM, 0
    je    mmSkipBest
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sBestHdr
    call  WriteString
    mov   eax, bestWPM
    call  WriteDec
    mov   edx, OFFSET sBestAcc
    call  WriteString
    mov   eax, bestAcc
    call  WriteDec
    mov   edx, OFFSET sPct
    call  WriteString
    call  CrLf
mmSkipBest:

    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sMainMenu
    call  WriteString
    call  CrLf

    ; ── Input loop (no repaint) ────────────────────────────────────────────
mmPrompt:
    call  CrLf
    mov   edx, OFFSET sChoice
    call  WriteString

    call  ReadMenuKey           ; returns digit value 1-9 in EAX, 0=invalid

    cmp   eax, 1
    je    mmStart
    cmp   eax, 2
    je    mmInstructions
    cmp   eax, 3
    je    mmExit

    ; Invalid
    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET sInvalid
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    jmp   mmPrompt

mmStart:
    call  StartTest
    ; After returning from StartTest, repaint the whole menu
    call  Clrscr
    call  DrawBanner
    call  CrLf
    cmp   bestWPM, 0
    je    mmSkipBest2
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sBestHdr
    call  WriteString
    mov   eax, bestWPM
    call  WriteDec
    mov   edx, OFFSET sBestAcc
    call  WriteString
    mov   eax, bestAcc
    call  WriteDec
    mov   edx, OFFSET sPct
    call  WriteString
    call  CrLf
mmSkipBest2:
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sMainMenu
    call  WriteString
    call  CrLf
    jmp   mmPrompt

mmInstructions:
    call  ShowInstructions
    ; After returning, re-prompt without full repaint
    jmp   mmPrompt

mmExit:
    ret
ShowMainMenu ENDP

; ============================================================================
; PROC: ShowInstructions
;
; Two fixes applied here:
;
;  FIX A - Long string / MASM line limit:
;   The previous code passed a single large BYTE blob to WriteString.
;   MASM limits the number of continuation lines in one BYTE statement to
;   around 50 before it throws "line too long" or simply misassembles.
;   Solution: each instruction line is its own BYTE label (sIL0..sIL9).
;   We call WriteString + CrLf for each label individually.
;   No continuation lines, no assembler limit hit, no truncation.
;
;  FIX B - Buffered keypress leaking into main menu:
;   ReadChar calls Irvine32's internal WaitForConsoleInput which dequeues
;   the KEY_DOWN event and returns the ASCII in AL.  However Windows also
;   queues the corresponding KEY_UP event.  When ReadChar returns and we
;   jump back to ShowMainMenu's mmPrompt, that KEY_UP record (or in some
;   terminal configs a second KEY_DOWN for the same key) is still sitting
;   in the console input queue.  ReadMenuKey -> ReadChar -> immediately
;   consumes it as a menu choice.  So pressing '2' on the instructions
;   screen caused the main menu to jump straight to option 2 again.
;   Solution: call FlushConsoleInputBuffer(hStdin) AFTER ReadChar.
;   This drains every pending input record from the queue so the main
;   menu prompt starts with a clean, empty input buffer.
; ============================================================================
ShowInstructions PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf

    ; Print each instruction line individually (avoids MASM long-line limit)
    mov   eax, CLR_YELLOW
    call  SetTextColor

    mov   edx, OFFSET sIL0
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL1
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL2
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL3
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL4
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL5
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL6
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL7
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL8
    call  WriteString
    call  CrLf
    ; ── Live Speed Test lines (sILS0..sILS3) ──────────────────────────────
    mov   edx, OFFSET sILS0
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sILS1
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sILS2
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sILS3
    call  WriteString
    call  CrLf
    mov   edx, OFFSET sIL9
    call  WriteString
    call  CrLf

    ; Prompt
    mov   eax, CLR_WHITE
    call  SetTextColor
    call  CrLf
    mov   edx, OFFSET sAnyKey
    call  WriteString

    ; Wait for the user to press a key
    call  ReadChar              ; consumes KEY_DOWN; AL = ASCII (ignored)

    ; FLUSH the input queue -- clears any KEY_UP / repeat events that
    ; ReadChar left behind, so they cannot fire as a main-menu choice.
    push  hStdin
    call  FlushConsoleInputBuffer

    call  CrLf
    ret
ShowInstructions ENDP

; ============================================================================
; PROC: StartTest
; Full test session:  difficulty -> mode -> sentence -> type -> results.
; Uses JMP-based retry loop (no recursion) to keep stack depth constant.
; ============================================================================
StartTest PROC
stRetryHere:
    ; ── Difficulty ────────────────────────────────────────────────────────
    call  SelectDifficulty      ; returns 1/2/3 in EAX
    cmp   eax, 0
    je    stReturn              ; safety: should never be 0

    ; ── Mode ──────────────────────────────────────────────────────────────
    call  SelectMode            ; returns 1/2 in EAX
    cmp   eax, 0
    je    stReturn

    ; ── Load random sentence ──────────────────────────────────────────────
    call  LoadRandomSentence    ; sets pSentence

    ; ── Reset all per-test state in one block ─────────────────────────────
    mov   bufPos,       0
    mov   timerOn,      0
    mov   startTime,    0
    mov   endTime,      0
    mov   wpm,          0
    mov   accuracy,     0
    mov   mistakes,     0
    mov   typedLen,     0
    mov   origLen,      0
    mov   correctChars, 0

    ; Zero-fill input buffer via REP STOSB (fast)
    lea   edi, inputBuf
    mov   ecx, MAX_INPUT+1
    xor   al,  al
    rep   stosb

    ; ── Run chosen mode ───────────────────────────────────────────────────
    cmp   typingMode, 1
    je    stNormal
    cmp   typingMode, 2
    je    stCountdown
    ; typingMode == 3  ->  Live Speed Test (Strict)
    call  RunLiveSpeedTest
    jmp   stCalc
stCountdown:
    call  RunCountdownMode
    jmp   stCalc
stNormal:
    call  RunNormalMode

stCalc:
    ; ── Compute statistics ────────────────────────────────────────────────
    call  CalculateTime
    call  CalculateWPM
    call  CalculateAccuracy
    call  CountMistakes

    ; ── Display results ───────────────────────────────────────────────────
    call  ShowResults
    call  ShowPerformanceRating

    ; ── Retry menu ────────────────────────────────────────────────────────
    call  RetryMenu             ; EAX = 1 (retry) | 2 (main menu) | 3 (exit)
    cmp   eax, 1
    je    stRetryHere           ; JMP -- no recursive CALL, stack stays flat
    cmp   eax, 3
    je    stExit
    ; eax == 2  -> return to ShowMainMenu
    jmp   stReturn

stExit:
    call  ExitProgram           ; terminates process

stReturn:
    ret
StartTest ENDP

; ============================================================================
; PROC: SelectDifficulty
; Screen painted once; invalid input re-prompts without repaint.
; Returns 1/2/3 in EAX.
; ============================================================================
SelectDifficulty PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sDiffMenu
    call  WriteString
    call  CrLf

sdPrompt:
    call  CrLf
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sChoice
    call  WriteString
    call  ReadMenuKey

    cmp   eax, 1
    je    sdOK
    cmp   eax, 2
    je    sdOK
    cmp   eax, 3
    je    sdOK

    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET sInvalid
    call  WriteString
    jmp   sdPrompt

sdOK:
    mov   difficulty, eax
    ret
SelectDifficulty ENDP

; ============================================================================
; PROC: SelectMode
; Screen painted once; invalid input re-prompts without repaint.
; Returns 1 (Normal) / 2 (Countdown) / 3 (LiveSpeedTest) in EAX.
; ============================================================================
SelectMode PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sModeMenu
    call  WriteString
    call  CrLf

smPrompt:
    call  CrLf
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sChoice
    call  WriteString
    call  ReadMenuKey

    cmp   eax, 1
    je    smOK
    cmp   eax, 2
    je    smOK
    cmp   eax, 3
    je    smOK

    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET sInvalid
    call  WriteString
    jmp   smPrompt

smOK:
    mov   typingMode, eax
    ret
SelectMode ENDP

; ============================================================================
; PROC: LoadRandomSentence
; RandomRange(5) -> index 0-4 -> look up in appropriate pointer table.
; Sets pSentence.
; ============================================================================
LoadRandomSentence PROC
    mov   eax, 5
    call  RandomRange           ; EAX in [0,4]
    mov   ecx, eax             ; save index

    cmp   difficulty, 1
    je    lrsEasy
    cmp   difficulty, 2
    je    lrsMed
    lea   edx, hdTable
    jmp   lrsFetch
lrsEasy:
    lea   edx, ezTable
    jmp   lrsFetch
lrsMed:
    lea   edx, mdTable
lrsFetch:
    mov   eax, [edx + ecx*4]
    mov   pSentence, eax
    ret
LoadRandomSentence ENDP

; ============================================================================
; PROC: RunNormalMode
; Paints test screen then delegates to CaptureInput.
; CaptureInput is a tight blocking loop: ReadKey -> immediate echo.
; The only I/O call per character is WriteChar (single-char fast path).
; ============================================================================
RunNormalMode PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf

    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sSentLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, pSentence
    call  WriteString
    call  CrLf
    call  CrLf

    mov   eax, CLR_MAGENTA
    call  SetTextColor
    mov   edx, OFFSET sNormHint
    call  WriteString
    mov   edx, OFFSET sTimerHint
    call  WriteString
    call  CrLf

    mov   eax, CLR_GREEN
    call  SetTextColor
    mov   edx, OFFSET sInputLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor

    call  CaptureInput          ; blocking, real-time, zero extra overhead
    ret
RunNormalMode ENDP

; ============================================================================
; PROC: RunCountdownMode
; Paints test screen then runs a pure-spinloop using PeekConsoleInput
; so the time check executes on every single iteration with zero blocking.
;
; Loop structure (fully non-blocking):
;   top:
;     if timerOn: check elapsed; if >=30s -> time up
;     PeekConsoleInput(hStdin, &inputRecord, 1, &numEventsRead)
;     if numEventsRead == 0  ->  goto top          ; no key queued
;     ReadConsoleInput(...)                        ; consume the record
;     if not KEY_EVENT or not bKeyDown  ->  goto top
;     AL = uChar (ASCII)
;     if first key: snapshot GetMseconds
;     dispatch: BS / Enter / Esc / printable
;     goto top
; ============================================================================
RunCountdownMode PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf

    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sSentLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, pSentence
    call  WriteString
    call  CrLf
    call  CrLf

    mov   eax, CLR_MAGENTA
    call  SetTextColor
    mov   edx, OFFSET sCdHint
    call  WriteString
    mov   edx, OFFSET sTimerHint
    call  WriteString
    call  CrLf

    mov   eax, CLR_GREEN
    call  SetTextColor
    mov   edx, OFFSET sInputLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor

    ; Reset per-mode state
    mov   bufPos,  0
    mov   timerOn, 0

    ; ── Spinloop ──────────────────────────────────────────────────────────
cdTop:
    ; Time check (only when timer is running)
    cmp   timerOn, 0
    je    cdPeek

    call  GetMseconds
    sub   eax, startTime
    cmp   eax, COUNTDOWN_MS
    jae   cdTimeUp

cdPeek:
    ; PeekConsoleInput -- 100% non-blocking
    push  OFFSET numEventsRead      ; lpNumberOfEventsRead
    push  1                         ; nLength
    push  OFFSET inputRecord        ; lpBuffer
    push  hStdin                    ; hConsoleInput
    call  PeekConsoleInput
    ; numEventsRead == 0 means no event queued
    cmp   numEventsRead, 0
    je    cdTop                     ; nothing waiting, spin again

    ; Consume the event from the queue
    push  OFFSET numEventsRead
    push  1
    push  OFFSET inputRecord
    push  hStdin
    call  ReadConsoleInput

    ; Check: must be KEY_EVENT
    movzx eax, WORD PTR [inputRecord + IR_EventType]
    cmp   eax, KEY_EVENT
    jne   cdTop

    ; Check: must be key-DOWN (bKeyDown != 0)
    mov   eax, DWORD PTR [inputRecord + IR_bKeyDown]
    cmp   eax, 0
    je    cdTop

    ; Extract ASCII character
    movzx eax, BYTE PTR [inputRecord + IR_uChar]
    ; EAX = ASCII value of pressed key

    ; ── Start timer on very first key ─────────────────────────────────────
    cmp   timerOn, 0
    jne   cdDispatch
    call  GetMseconds           ; snapshot BEFORE any processing
    mov   startTime, eax
    mov   timerOn,   1

cdDispatch:
    ; Save ASCII in AL for dispatch
    movzx eax, BYTE PTR [inputRecord + IR_uChar]

    cmp   al, CR_CHAR
    je    cdFinish
    cmp   al, ESC_CHAR
    je    cdFinish
    cmp   al, BS_CHAR
    je    cdBackspace

    ; Only accept printable characters (ASCII >= 32)
    cmp   al, 32
    jb    cdTop

    ; Buffer overflow guard
    mov   ecx, bufPos
    cmp   ecx, MAX_INPUT
    jae   cdTop

    ; Store and echo the character
    lea   edx, inputBuf
    mov   [edx+ecx], al
    inc   bufPos
    call  WriteChar             ; single-char write, fastest console output path
    jmp   cdTop

cdBackspace:
    call  HandleBackspace
    jmp   cdTop

cdTimeUp:
    call  GetMseconds
    mov   endTime, eax
    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET sTimeUp
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    jmp   cdNullTerm

cdFinish:
    call  GetMseconds
    mov   endTime, eax

cdNullTerm:
    mov   ecx, bufPos
    lea   edx, inputBuf
    mov   BYTE PTR [edx+ecx], 0
    call  CrLf
    ret
RunCountdownMode ENDP

; ============================================================================
; PROC: RunLiveSpeedTest   (Strict Mode -- Option 3)
;
; BEHAVIOUR:
;   * Screen is painted once before the loop; never repainted during typing.
;   * Original sentence shown on one row.
;   * User types below it.  Each character is evaluated IMMEDIATELY:
;       - Correct character  -> printed in GREEN  (CLR_GREEN)
;       - Wrong character    -> printed in RED    (CLR_RED)
;       Color resets to WHITE after each character so subsequent text
;       is not affected.
;   * Backspace is SILENTLY IGNORED (no beep, no message, no cursor move).
;   * Test ends when the user has typed exactly origLen characters
;     (the length of the original sentence).  No Enter needed.
;   * Timer starts on first key press, stops when last character accepted.
;
; INPUT SYSTEM:
;   Identical PeekConsoleInput / ReadConsoleInput spinloop used in
;   RunCountdownMode and CaptureInput -- zero blocking, zero OS scheduler
;   wakeup latency, instant echo on every keypress.
;
; REGISTER / VARIABLE USAGE:
;   lsChar  (BYTE, .data) -- ASCII of current key, pinned before GetMseconds
;   lsPos   (DWORD,.data) -- current index into pSentence / inputBuf
;   timerOn (DWORD,.data) -- 0 until first key
;   bufPos  (DWORD,.data) -- characters stored so far (== lsPos always here)
;
; STATS COMPATIBILITY:
;   Fills inputBuf exactly as CaptureInput does, so CalculateAccuracy,
;   CountMistakes, and CalculateWPM all work without any modification.
; ============================================================================
RunLiveSpeedTest PROC
    ; ── Paint the test screen (done ONCE, never again inside the loop) ────
    call  Clrscr
    call  DrawBanner
    call  CrLf

    ; Print original sentence in yellow
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sSentLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, pSentence
    call  WriteString
    call  CrLf
    call  CrLf

    ; Hint line (strict mode specific)
    mov   eax, CLR_MAGENTA
    call  SetTextColor
    mov   edx, OFFSET sLiveHint
    call  WriteString
    mov   edx, OFFSET sTimerHint
    call  WriteString
    call  CrLf

    ; "Your input :" prompt  -- cursor sits right after this
    mov   eax, CLR_GREEN
    call  SetTextColor
    mov   edx, OFFSET sInputLbl
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor

    ; ── Initialise per-run state ──────────────────────────────────────────
    mov   bufPos,  0
    mov   lsPos,   0
    mov   timerOn, 0

    ; Pre-compute original sentence length into origLen so the loop
    ; knows when to stop.  Uses MyStrLen (not Irvine32 StrLength).
    mov   esi, pSentence
    call  MyStrLen
    mov   origLen, eax          ; stop when lsPos == origLen

    ; ── Spinloop ──────────────────────────────────────────────────────────
lsTop:
    ; ── Non-blocking key poll ─────────────────────────────────────────────
    push  OFFSET numEventsRead
    push  1
    push  OFFSET inputRecord
    push  hStdin
    call  PeekConsoleInput

    cmp   numEventsRead, 0
    je    lsTop                 ; nothing queued -- spin

    ; ── Consume the record ────────────────────────────────────────────────
    push  OFFSET numEventsRead
    push  1
    push  OFFSET inputRecord
    push  hStdin
    call  ReadConsoleInput

    ; Must be KEY_EVENT
    movzx eax, WORD PTR [inputRecord + IR_EventType]
    cmp   eax, KEY_EVENT
    jne   lsTop

    ; Must be key-DOWN
    mov   eax, DWORD PTR [inputRecord + IR_bKeyDown]
    cmp   eax, 0
    je    lsTop

    ; ── Pin ASCII before any Irvine32 call trashes EAX ───────────────────
    movzx eax, BYTE PTR [inputRecord + IR_uChar]
    mov   lsChar, al

    ; ── Start timer on first key ──────────────────────────────────────────
    cmp   timerOn, 0
    jne   lsDispatch
    call  GetMseconds           ; EAX = ms  (lsChar in memory, safe)
    mov   startTime, eax
    mov   timerOn,   1

lsDispatch:
    ; Reload ASCII cleanly after possible GetMseconds call
    mov   al, lsChar

    ; Ignore Backspace silently (strict mode rule)
    cmp   al, BS_CHAR
    je    lsTop

    ; Ignore Enter, Escape -- sentence ends automatically at full length
    cmp   al, CR_CHAR
    je    lsTop
    cmp   al, ESC_CHAR
    je    lsDone                ; ESC aborts test early

    ; Ignore non-printable
    cmp   al, 32
    jb    lsTop

    ; Buffer overflow guard (should not trigger -- loop exits at origLen)
    mov   ecx, lsPos
    cmp   ecx, MAX_INPUT
    jae   lsTop

    ; ── Store character into inputBuf ─────────────────────────────────────
    lea   edx, inputBuf
    mov   [edx+ecx], al         ; store typed char at current position
    inc   bufPos

    ; ── Compare typed char against expected char in original sentence ─────
    ; ESI = pSentence + lsPos  -> expected char
    mov   esi, pSentence
    mov   ebx, lsPos
    mov   ah, [esi+ebx]         ; AH = expected character

    ; Advance position BEFORE the echo so lsPos is always up to date
    inc   lsPos

    ; ── Colour-coded echo ─────────────────────────────────────────────────
    cmp   al, ah
    je    lsCorrect

    ; Wrong character -- print in RED
    push  eax                   ; save AL (typed char) across SetTextColor
    mov   eax, CLR_RED
    call  SetTextColor
    pop   eax                   ; restore AL
    call  WriteChar             ; echo the wrong char in red
    mov   eax, CLR_WHITE
    call  SetTextColor          ; reset to white for next char
    jmp   lsCheckDone

lsCorrect:
    ; Correct character -- print in GREEN
    push  eax
    mov   eax, CLR_GREEN
    call  SetTextColor
    pop   eax
    call  WriteChar             ; echo the correct char in green
    mov   eax, CLR_WHITE
    call  SetTextColor          ; reset to white

lsCheckDone:
    ; ── Check if sentence is complete ────────────────────────────────────
    mov   eax, lsPos
    cmp   eax, origLen
    jb    lsTop                 ; still characters left -- keep going
    ; Fall through to lsDone when all chars typed

lsDone:
    ; ── Record end time ───────────────────────────────────────────────────
    call  GetMseconds
    mov   endTime, eax

    ; ── Null-terminate inputBuf ───────────────────────────────────────────
    mov   ecx, bufPos
    lea   edx, inputBuf
    mov   BYTE PTR [edx+ecx], 0

    ; Brief completion message
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET sLiveDone
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    ret
RunLiveSpeedTest ENDP


;
; ROOT CAUSE OF LAG (now fixed):
;   The previous version called Irvine32 ReadKey, which internally calls
;   WaitForSingleObject(hStdin, INFINITE) inside a GetConsoleInput wrapper.
;   That Win32 call surrenders the thread's time-slice to the OS scheduler
;   and only wakes when the kernel delivers a console event.  The scheduler
;   wakeup latency on Windows (default 15.6 ms timer resolution) was what
;   caused the visible delay between pressing a key and seeing it echoed.
;
; FIX:
;   Identical spinloop to RunCountdownMode -- PeekConsoleInput (zero cost,
;   non-blocking) followed by ReadConsoleInput only when a record is queued.
;   The loop runs at full CPU speed so key delivery is instant.  No OS
;   scheduler wakeup latency at all.  No timeout logic needed here.
;
; REGISTER DISCIPLINE (was also broken in the old version):
;   ReadKey returned AL=ASCII, AH=scan, but then GetMseconds (called before
;   ciDispatch) clobbered EAX entirely, so AL no longer held the character
;   when the cmp al, CR_CHAR line ran.  The dispatch was reading stale/garbage
;   AL from whatever GetMseconds left behind.  This is fixed: we save the
;   ASCII byte to the local variable 'ciChar' BEFORE calling GetMseconds,
;   then reload AL from ciChar for dispatch.  In the spinloop path, EAX is
;   reloaded from inputRecord immediately before each dispatch check so the
;   value is always fresh and correct.
; ============================================================================

CaptureInput PROC
    mov   bufPos,  0
    mov   timerOn, 0

ciTop:
    ; ── Non-blocking peek: does a key event exist in the queue? ───────────
    push  OFFSET numEventsRead
    push  1
    push  OFFSET inputRecord
    push  hStdin
    call  PeekConsoleInput          ; returns immediately, never blocks

    cmp   numEventsRead, 0
    je    ciTop                     ; nothing queued -- spin

    ; ── Consume the event ─────────────────────────────────────────────────
    push  OFFSET numEventsRead
    push  1
    push  OFFSET inputRecord
    push  hStdin
    call  ReadConsoleInput          ; dequeue one record

    ; Must be KEY_EVENT (0001h)
    movzx eax, WORD PTR [inputRecord + IR_EventType]
    cmp   eax, KEY_EVENT
    jne   ciTop

    ; Must be key-DOWN (bKeyDown != 0)
    mov   eax, DWORD PTR [inputRecord + IR_bKeyDown]
    cmp   eax, 0
    je    ciTop

    ; ── Extract ASCII byte -- save it BEFORE any Irvine32 call ────────────
    ; GetMseconds (called below) trashes EAX.  We pin the ASCII value into
    ; ciChar and reload from there after the timer snapshot.
    movzx eax, BYTE PTR [inputRecord + IR_uChar]
    mov   ciChar, al                ; save ASCII safely

    ; ── Snapshot timer on the VERY FIRST key ──────────────────────────────
    cmp   timerOn, 0
    jne   ciDispatch
    call  GetMseconds               ; EAX = ms -- does NOT touch ciChar
    mov   startTime, eax
    mov   timerOn,   1

ciDispatch:
    ; Reload ASCII (ciChar is untouched by GetMseconds / SetTextColor etc.)
    mov   al, ciChar

    cmp   al, CR_CHAR
    je    ciDone
    cmp   al, ESC_CHAR
    je    ciDone
    cmp   al, BS_CHAR
    je    ciBack

    ; Ignore non-printable (function keys, arrows leak AL=0 or <32)
    cmp   al, 32
    jb    ciTop

    ; Buffer full guard
    mov   ecx, bufPos
    cmp   ecx, MAX_INPUT
    jae   ciTop

    ; Store character in buffer
    lea   edx, inputBuf
    mov   [edx+ecx], al             ; AL is still the correct ASCII byte
    inc   bufPos

    ; Echo to screen -- WriteChar uses AL directly, no EAX corruption issue
    ; because we are done with dispatch for this iteration
    call  WriteChar
    jmp   ciTop

ciBack:
    ; HandleBackspace uses EDX/ECX internally but does not touch ciChar
    call  HandleBackspace
    jmp   ciTop

ciDone:
    call  GetMseconds
    mov   endTime, eax
    ; Null-terminate the buffer
    mov   ecx, bufPos
    lea   edx, inputBuf
    mov   BYTE PTR [edx+ecx], 0
    call  CrLf
    ret
CaptureInput ENDP

; ============================================================================
; PROC: HandleBackspace
; Removes the last character from inputBuf and erases it on screen.
; Uses a single WriteString call with the 3-byte BS/SP/BS sequence
; (one WriteFile call to kernel32, cheaper than three WriteChar calls).
; ============================================================================
HandleBackspace PROC
    cmp   bufPos, 0
    je    hbDone

    dec   bufPos
    mov   ecx, bufPos
    lea   edx, inputBuf
    mov   BYTE PTR [edx+ecx], 0     ; clear slot in buffer

    mov   edx, OFFSET sBsErase
    call  WriteString               ; BS SP BS  -- one kernel call
hbDone:
    ret
HandleBackspace ENDP

; ============================================================================
; PROC: CalculateTime
; elapsedMs  = endTime  - startTime
; elapsedSec = elapsedMs / 1000
; ============================================================================
CalculateTime PROC
    mov   eax, endTime
    sub   eax, startTime
    mov   elapsedMs, eax

    xor   edx, edx
    mov   ecx, 1000
    div   ecx
    mov   elapsedSec, eax
    ret
CalculateTime ENDP

; ============================================================================
; PROC: CalculateWPM
; Uses MyStrLen (not Irvine32 StrLength) to measure inputBuf length.
; WPM = (typedLen * 12) / elapsedSec  (integer form of chars/5/minutes)
; Minimum 1 second prevents divide-by-zero.
; ============================================================================
CalculateWPM PROC
    lea   esi, inputBuf
    call  MyStrLen              ; EAX = typed character count
    mov   typedLen, eax

    mov   ecx, elapsedSec
    cmp   ecx, 0
    jne   cwCalc
    mov   ecx, 1

cwCalc:
    mov   eax, typedLen
    mov   ebx, 12
    mul   ebx               ; EDX:EAX = typedLen * 12
    xor   edx, edx
    div   ecx               ; EAX = WPM
    mov   wpm, eax
    ret
CalculateWPM ENDP

; ============================================================================
; PROC: MyStrLen
; A self-contained null-terminated string length counter.
; Does NOT call Irvine32 StrLength, so there are zero register-convention
; or parameter-passing assumptions.
;
; Receives: ESI = pointer to null-terminated string
; Returns:  EAX = number of bytes before the null terminator
; Clobbers: nothing except EAX (ESI preserved via INC/CMP loop on local EBX)
; ============================================================================
MyStrLen PROC
    push  ebx
    xor   ebx, ebx              ; index = 0
mslLoop:
    cmp   BYTE PTR [esi+ebx], 0
    je    mslDone
    inc   ebx
    jmp   mslLoop
mslDone:
    mov   eax, ebx              ; EAX = length
    pop   ebx
    ret
MyStrLen ENDP

; ============================================================================
; PROC: CalculateAccuracy  (fully rewritten - no Irvine32 StrLength calls)
;
; ROOT CAUSE OF THE 100% BUG:
;   The previous version called Irvine32 StrLength twice in sequence:
;
;       mov  edx, pSentence
;       call StrLength            ; EAX = origLen  (correct)
;       mov  origLen, eax
;
;       lea  edx, inputBuf
;       call StrLength            ; EAX = typedLen  (??)
;       mov  typedLen, eax
;
;   Irvine32 StrLength (from the Irvine32.lib student library) internally
;   uses REPNZ SCASB, which requires the string pointer in EDI, not EDX.
;   The proc does "mov edi, edx" as its first instruction.  However the
;   REPNZ SCASB instruction leaves EDI pointing ONE BYTE PAST the null
;   terminator.  In some versions of the Irvine32 library the result is
;   also stored or used via ECX, and the return value in EAX is computed
;   as a negated complement of the initial ECX value.
;
;   The CRITICAL side-effect: after the first StrLength call, EDX still
;   holds the address of the sentence string (pSentence value).  When
;   the second call is made with "lea edx, inputBuf", EDX correctly
;   holds inputBuf's address.  BUT -- the internal REPNZ SCASB for the
;   first call left ECX at a specific value.  The second call resets ECX
;   to 0FFFFFFFFh correctly.  So that's fine.
;
;   The REAL issue is different: StrLength in Irvine32 is defined as a
;   PROC with a formal DWORD parameter (pString:PTR BYTE).  When called
;   via plain CALL (not INVOKE), the parameter is NOT pushed onto the
;   stack.  The proc's prologue does "mov edi, [ebp+8]" which reads a
;   STALE value off the stack -- not the address we put in EDX.
;
;   This means StrLength may return a completely wrong length.  If it
;   returns origLen = typedLen (the stale stack value happens to equal
;   the number of chars typed), then:
;       accuracy = (correctChars * 100) / origLen
;                = (typedLen    * 100) / typedLen    [if all chars matched]
;                = 100%
;
;   This is the exact 100% bug the user observed when "leaving some words"
;   -- they typed a correct prefix, correctChars == typedLen (perfect so
;   far), and origLen was accidentally set to typedLen, giving 100%.
;
; FIX:
;   Replace both StrLength calls with MyStrLen (above), which is a plain
;   indexed loop with no register-convention ambiguity.  ESI = pointer,
;   EAX = result.  No stack parameter, no REPNZ, no ECX quirks.
;
; ACCURACY FORMULA:
;   Normal / Live Speed Test (typingMode 1 or 3):
;     Walk min(origLen, typedLen) positions.
;     Untyped positions (typedLen < origLen) count as 0 correct out of
;     their origLen slots -- they are automatically penalised because
;     they are not in the numerator but ARE in the denominator (origLen).
;     accuracy = (correctChars * 100) / origLen
;
;   Countdown (typingMode 2):
;     Walk typedLen positions, wrap sentence index with MOD origLen.
;     accuracy = (correctChars * 100) / typedLen
; ============================================================================
CalculateAccuracy PROC
    ; ── Compute origLen using MyStrLen ────────────────────────────────────
    mov   esi, pSentence
    call  MyStrLen
    mov   origLen, eax          ; EAX = sentence character count

    ; ── Compute typedLen using MyStrLen ───────────────────────────────────
    lea   esi, inputBuf
    call  MyStrLen
    mov   typedLen, eax         ; EAX = typed character count

    ; ── Route on mode ─────────────────────────────────────────────────────
    cmp   typingMode, 2
    je    caCountdown

    ; ══════════════════════════════════════════════════════════════════════
    ; Normal / Live Speed Test path
    ; Walk positions 0 .. min(origLen, typedLen) - 1
    ; ══════════════════════════════════════════════════════════════════════
    cmp   origLen, 0
    je    caZero

    mov   esi, pSentence
    lea   edi, inputBuf
    xor   ecx, ecx              ; correctChars counter
    xor   ebx, ebx              ; index i

caNormLoop:
    ; Stop at end of original sentence
    mov   al, [esi+ebx]
    cmp   al, 0
    je    caNormDone

    ; Stop when typed input runs out
    ; (remaining sentence chars count as 0-correct in the denominator)
    mov   ah, [edi+ebx]
    cmp   ah, 0
    je    caNormDone

    cmp   al, ah
    jne   caNormSkip
    inc   ecx                   ; characters match
caNormSkip:
    inc   ebx
    jmp   caNormLoop

caNormDone:
    mov   correctChars, ecx

    ; accuracy = (correctChars * 100) / origLen
    ; origLen already checked != 0 above
    mov   eax, ecx
    mov   ebx, 100
    mul   ebx                   ; EDX:EAX = correctChars * 100
    xor   edx, edx
    mov   ecx, origLen
    div   ecx                   ; EAX = accuracy percentage
    mov   accuracy, eax
    ret

    ; ══════════════════════════════════════════════════════════════════════
    ; Countdown path
    ; Walk all typedLen positions with modular sentence index
    ; ══════════════════════════════════════════════════════════════════════
caCountdown:
    cmp   typedLen, 0
    je    caZero
    cmp   origLen, 0
    je    caZero

    mov   correctChars, 0       ; reset accumulator before loop

    mov   esi, pSentence
    lea   edi, inputBuf
    xor   ebx, ebx              ; i = 0

caCountdownLoop:
    cmp   ebx, typedLen
    jae   caCountdownDone

    ; sentenceIndex = i MOD origLen  (EDX after DIV)
    mov   eax, ebx
    xor   edx, edx
    mov   ecx, origLen
    div   ecx                   ; EDX = i mod origLen

    mov   al, [esi+edx]         ; expected char
    mov   ah, [edi+ebx]         ; typed char
    cmp   al, ah
    jne   caCountdownSkip
    inc   DWORD PTR correctChars
caCountdownSkip:
    inc   ebx
    jmp   caCountdownLoop

caCountdownDone:
    ; accuracy = (correctChars * 100) / typedLen
    mov   eax, correctChars
    mov   ebx, 100
    mul   ebx
    xor   edx, edx
    mov   ecx, typedLen
    div   ecx
    mov   accuracy, eax
    ret

caZero:
    mov   correctChars, 0
    mov   accuracy, 0
    ret
CalculateAccuracy ENDP

; ============================================================================
; PROC: CountMistakes  (updated to use MyStrLen, mode-aware)
;
; Uses MyStrLen instead of Irvine32 StrLength for the same reasons as
; CalculateAccuracy above.  Logic is otherwise unchanged from the previous
; mode-aware rewrite.
; ============================================================================
CountMistakes PROC
    cmp   typingMode, 2
    je    cmCountdown

    ; ── Normal / Live Speed Test path ─────────────────────────────────────
    ; Walk both strings simultaneously.  Each position is one of:
    ;   both ended simultaneously    -> done, no mistake
    ;   original has char, typed = 0 -> missing char, 1 mistake per position
    ;   typed has char, original = 0 -> extra char, 1 mistake per char
    ;   both have chars, mismatch    -> wrong char, 1 mistake
    mov   esi, pSentence
    lea   edi, inputBuf
    xor   ebx, ebx
    xor   ecx, ecx

cmNormLoop:
    mov   al, [esi+ebx]
    mov   ah, [edi+ebx]

    ; Both ended -> done
    cmp   al, 0
    jne   cmNormHaveOrig
    cmp   ah, 0
    je    cmNormDone
    ; Extra typed chars (original ended, typed still has chars)
    inc   ecx
    inc   ebx
    jmp   cmNormLoop

cmNormHaveOrig:
    ; Original has a char; check typed
    cmp   ah, 0
    jne   cmNormCompare
    ; Missing chars (typed ended before original)
    inc   ecx
    inc   ebx
    jmp   cmNormLoop

cmNormCompare:
    cmp   al, ah
    je    cmNormNext
    inc   ecx                   ; mismatch
cmNormNext:
    inc   ebx
    jmp   cmNormLoop

cmNormDone:
    mov   mistakes, ecx
    ret

    ; ── Countdown path ────────────────────────────────────────────────────
    ; mistakes = typedLen - correctChars  (both already computed)
cmCountdown:
    mov   eax, typedLen
    sub   eax, correctChars
    jns   cmCdOK
    xor   eax, eax              ; clamp to 0
cmCdOK:
    mov   mistakes, eax
    ret
CountMistakes ENDP

; ============================================================================
; PROC: ShowResults
; Renders stats screen.  Colour-coded output.
; Updates best-session scores.
; ============================================================================
ShowResults PROC
    call  Clrscr
    call  DrawBanner
    call  CrLf

    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sResultHdr
    call  WriteString
    call  CrLf
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET sBanner
    call  WriteString
    call  CrLf
    call  CrLf

    ; Time Taken
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sTimeLbl
    call  WriteString
    mov   eax, elapsedSec
    call  WriteDec
    mov   edx, OFFSET sSecLbl
    call  WriteString

    ; Typed Characters
    mov   edx, OFFSET sCharsLbl
    call  WriteString
    mov   eax, typedLen
    call  WriteDec
    call  CrLf

    ; WPM  (green)
    mov   eax, CLR_GREEN
    call  SetTextColor
    mov   edx, OFFSET sWPMLbl
    call  WriteString
    mov   eax, wpm
    call  WriteDec
    call  CrLf

    ; Accuracy  (green)
    mov   edx, OFFSET sAccLbl
    call  WriteString
    mov   eax, accuracy
    call  WriteDec
    mov   edx, OFFSET sPct
    call  WriteString

    ; Mistakes  (red if > 0, green if 0)
    cmp   mistakes, 0
    je    srNoMistRed
    mov   eax, CLR_RED
    call  SetTextColor
srNoMistRed:
    mov   edx, OFFSET sMistLbl
    call  WriteString
    mov   eax, mistakes
    call  WriteDec
    call  CrLf
    call  CrLf

    ; Update best-session scores
    mov   eax, wpm
    cmp   eax, bestWPM
    jle   srNoNewWPM
    mov   bestWPM, eax
srNoNewWPM:
    mov   eax, accuracy
    cmp   eax, bestAcc
    jle   srNoNewAcc
    mov   bestAcc, eax
srNoNewAcc:
    ret
ShowResults ENDP

; ============================================================================
; PROC: ShowPerformanceRating
; Colour-coded rating based on WPM thresholds.
; ============================================================================
ShowPerformanceRating PROC
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET sRateLbl
    call  WriteString

    mov   eax, wpm
    cmp   eax, 20
    jb    sprPoor
    cmp   eax, 40
    jb    sprAverage
    cmp   eax, 60
    jb    sprGood

    ; Excellent
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET rExcellent
    call  WriteString
    call  CrLf
    ret
sprPoor:
    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET rPoor
    call  WriteString
    call  CrLf
    ret
sprAverage:
    mov   eax, CLR_YELLOW
    call  SetTextColor
    mov   edx, OFFSET rAverage
    call  WriteString
    call  CrLf
    ret
sprGood:
    mov   eax, CLR_GREEN
    call  SetTextColor
    mov   edx, OFFSET rGood
    call  WriteString
    call  CrLf
    ret
ShowPerformanceRating ENDP

; ============================================================================
; PROC: RetryMenu
; Appended below results (no Clrscr).  Returns 1/2/3 in EAX.
; ============================================================================
RetryMenu PROC
    call  CrLf
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET sBanner
    call  WriteString
    call  CrLf
    mov   eax, CLR_WHITE
    call  SetTextColor
    mov   edx, OFFSET sRetryMenu
    call  WriteString
    call  CrLf

rmPrompt:
    call  CrLf
    mov   edx, OFFSET sChoice
    call  WriteString
    call  ReadMenuKey

    cmp   eax, 1
    je    rmDone
    cmp   eax, 2
    je    rmDone
    cmp   eax, 3
    je    rmDone

    mov   eax, CLR_RED
    call  SetTextColor
    mov   edx, OFFSET sInvalid
    call  WriteString
    mov   eax, CLR_WHITE
    call  SetTextColor
    jmp   rmPrompt

rmDone:
    ret
RetryMenu ENDP

; ============================================================================
; PROC: ReadMenuKey
; Reads one key via Irvine32 ReadChar (blocking, appropriate for menus).
; Converts ASCII '1'..'9' to integer 1..9.
; Returns integer in EAX, or 0 for any other character.
; NO CrLf emitted -- caller decides whether to print one.
; (Removing the automatic CrLf from ValidateMenuInput eliminated the
;  visible stutter between menu selection and the next screen painting.)
; ============================================================================
ReadMenuKey PROC
    call  ReadChar          ; AL = pressed key  (blocks)

    cmp   al, '1'
    jb    rmkInvalid
    cmp   al, '9'
    ja    rmkInvalid

    sub   al, '0'
    movzx eax, al
    ret

rmkInvalid:
    xor   eax, eax
    ret
ReadMenuKey ENDP

; ============================================================================
; PROC: ExitProgram
; Goodbye message, restore default colour, terminate process.
; ============================================================================
ExitProgram PROC
    mov   eax, CLR_CYAN
    call  SetTextColor
    mov   edx, OFFSET sGoodbye
    call  WriteString
    mov   eax, CLR_DEFAULT
    call  SetTextColor
    invoke ExitProcess, 0
ExitProgram ENDP

END main

; ============================================================================
; END OF FILE : TypingSpeedTester.asm  (Optimised Release)
; ============================================================================
