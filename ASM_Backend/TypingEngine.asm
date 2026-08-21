; ============================================================================
; File     : TypingEngine.asm   (v2 - all bugs fixed)
; Role     : Assembly DLL backend for the Typing Speed Tester GUI
;
; ── ROOT CAUSE OF AccessViolationException ────────────────────────────────────
;
;   BUG 1 (CRITICAL) -- OFFSET in a DLL is an RVA, not a runtime VA
;   ──────────────────────────────────────────────────────────────────
;   The original code used:
;       ezTable  DWORD  OFFSET ez0, OFFSET ez1, OFFSET ez2, OFFSET ez3, OFFSET ez4
;   In a .EXE with a fixed load address, OFFSET equals the runtime address.
;   In a .DLL the OS loads the module at an arbitrary base address chosen by
;   ASLR (Address Space Layout Randomisation).  OFFSET gives the RVA (offset
;   from image base zero).  When TST_GetSentence reads [edx + ebx*4] it gets
;   the RVA, then does MOV AL,[ESI+EBX] treating the RVA as a pointer.  The
;   RVA (e.g. 0x00001073) is not a mapped address in the process -- instant
;   ACCESS VIOLATION.  This is 100% of the crash.
;
;   FIX: Abolish the pointer tables.  Use a nested if/else dispatch with LEA
;   to load the address of each sentence.  LEA computes the actual VA at
;   runtime using the real load address of the DLL image -- always correct.
;
;   BUG 2 -- callee-saved registers EBX/ESI/EDI not preserved in internal procs
;   ────────────────────────────────────────────────────────────────────────────
;   The Windows x86 ABI requires EBX, ESI, EDI, EBP to be preserved across
;   calls.  The .NET JIT keeps live values in these registers.  If the DLL
;   trashes them, the managed code malfunctions silently or crashes.
;   FIX: USES EBX ESI EDI on every proc that touches those registers.
;
;   BUG 3 -- CopyStr decrements ECX before the loop (potential wrap-to-maxint)
;   ────────────────────────────────────────────────────────────────────────────
;   "dec ecx" before the loop: if caller passes bufLen=0 or bufLen=1, ECX
;   wraps to 0xFFFFFFFF and the loop runs until it writes into unmapped memory.
;   FIX: compute (bufLen-1) inline as the capacity check, guard bufLen==0.
;
;   BUG 4 -- QueryPerformanceCounter PROTO never used, causes linker warning
;   ────────────────────────────────────────────────────────────────────────────
;   REMOVED.  Only GetTickCount is needed.
;
;   BUG 5 -- x86 vs x64_x86 prompt
;   ────────────────────────────────────────────────────────────────────────────
;   Not a code bug.  The plain "x86 Native Tools" prompt often lacks the x86
;   Windows SDK lib path.  The "x64_x86 Cross Tools" prompt (64-bit host,
;   32-bit target) always has the correct SDK paths.  Use x64_x86.
;   /MACHINE:X86 added to link command to remove any ambiguity.
;
; ── BUILD ─────────────────────────────────────────────────────────────────────
;   Open: "x64_x86 Cross Tools Command Prompt for VS 20XX"
;   cd:   TypingSpeedTester\ASM_Backend\
;   Run:  build_dll.bat
; ============================================================================

.686
.MODEL flat, stdcall

; Only Win32 call we make internally
GetTickCount PROTO STDCALL

; ─────────────────────────────────────────────────────────────────────────────
; DATA SEGMENT
; ─────────────────────────────────────────────────────────────────────────────
.data

rngSeed   DWORD  0DEADC0DEh     ; overwritten by TST_Randomize at startup

; ── Easy sentences ────────────────────────────────────────────────────────────
ez0  BYTE  "cat runs fast",0
ez1  BYTE  "i like apples",0
ez2  BYTE  "sun is bright",0
ez3  BYTE  "the dog is big",0
ez4  BYTE  "my pen is red",0

; ── Medium sentences ──────────────────────────────────────────────────────────
md0  BYTE  "programming improves logic skills",0
md1  BYTE  "assembly language needs focus",0
md2  BYTE  "typing quickly saves time",0
md3  BYTE  "practice makes a programmer better",0
md4  BYTE  "clean code is easy to maintain",0

; ── Hard sentences ────────────────────────────────────────────────────────────
hd0  BYTE  "low level programming requires patience and precision",0
hd1  BYTE  "performance optimization depends on efficient algorithms",0
hd2  BYTE  "assembly language teaches memory and processor behavior",0
hd3  BYTE  "bitwise operations manipulate data at the hardware level",0
hd4  BYTE  "register allocation minimizes memory access latency greatly",0

; ── Shared state written by TST_CalcAccuracy, read by TST_CountMistakes ───────
g_correctChars  DWORD  0
g_typedLen      DWORD  0
g_origLen       DWORD  0

; ─────────────────────────────────────────────────────────────────────────────
; CODE SEGMENT
; ─────────────────────────────────────────────────────────────────────────────
.code

; ============================================================================
; DllMain -- required Windows DLL entry point
; Returns 1 (TRUE) to allow load to succeed
; ============================================================================
DllMain PROC hModule:DWORD, fdwReason:DWORD, lpvReserved:DWORD
    mov  eax, 1
    ret
DllMain ENDP

; ============================================================================
; INTERNAL: MyStrLen
; In  : ESI = pointer to null-terminated ANSI string
; Out : EAX = character count (not including null)
; Preserves all registers except EAX
; ============================================================================
MyStrLen PROC USES ecx esi
    xor   ecx, ecx
mslLoop:
    cmp   BYTE PTR [esi+ecx], 0
    je    mslDone
    inc   ecx
    jmp   mslLoop
mslDone:
    mov   eax, ecx
    ret
MyStrLen ENDP

; ============================================================================
; INTERNAL: LCG_Next
; Updates rngSeed and returns the next DWORD pseudo-random value in EAX.
; Uses Knuth / Numerical Recipes LCG constants.
; Preserves EBX, ESI, EDI
; ============================================================================
LCG_Next PROC USES ecx edx
    mov   eax, rngSeed
    mov   ecx, 1664525
    mul   ecx               ; EDX:EAX = seed * 1664525
    add   eax, 1013904223
    mov   rngSeed, eax      ; new seed stored
    ret                     ; EAX = pseudo-random DWORD
LCG_Next ENDP

; ============================================================================
; INTERNAL: LCG_Range
; In  : ECX = upper bound (exclusive), must be > 0
; Out : EAX = value in [0, ECX-1]
; Preserves EBX, ESI, EDI
; ============================================================================
LCG_Range PROC
    ; We need ECX after the call to LCG_Next, but LCG_Next's USES directive
    ; saves/restores ECX for its own use.  So we must save our range value
    ; ourselves before the call.
    push  ecx               ; save range
    call  LCG_Next          ; EAX = random DWORD (ECX untouched by our push)
    pop   ecx               ; restore range
    xor   edx, edx
    div   ecx               ; EDX = EAX mod range  (EAX = quotient, ignore)
    mov   eax, edx          ; return the remainder
    ret
LCG_Range ENDP

; ============================================================================
; INTERNAL: CopyStr
; Copies a null-terminated string from ESI to EDI.
; In  : ESI = source string pointer
;       EDI = destination buffer pointer
;       ECX = destination buffer size in bytes (must be >= 1)
; Out : EAX = number of bytes written (not including null terminator)
; Always null-terminates the destination.
; Preserves EBX, ESI, EDI
; ============================================================================
CopyStr PROC USES ebx esi edi
    cmp   ecx, 0
    je    csDone0           ; zero-size buffer -- write nothing

    xor   ebx, ebx          ; index = 0
csLoop:
    ; Reserve one slot for the null terminator: stop when index == bufLen-1
    mov   eax, ecx
    dec   eax               ; eax = bufLen - 1
    cmp   ebx, eax
    jae   csNullTerm        ; reached capacity

    mov   al, [esi+ebx]     ; load source byte
    cmp   al, 0
    je    csNullTerm        ; source string ended

    mov   [edi+ebx], al     ; store to destination
    inc   ebx
    jmp   csLoop

csNullTerm:
    mov   BYTE PTR [edi+ebx], 0   ; null-terminate destination
    mov   eax, ebx                ; return count of bytes written
    ret

csDone0:
    xor   eax, eax          ; zero bytes written
    ret
CopyStr ENDP

; ============================================================================
; EXPORT: TST_Randomize
; Seeds the internal PRNG from the system tick counter.
; Call once at application startup before any TST_GetSentence calls.
; C#: static extern void TST_Randomize();
; ============================================================================
TST_Randomize PROC
    call  GetTickCount
    mov   rngSeed, eax
    ret
TST_Randomize ENDP

; ============================================================================
; EXPORT: TST_GetSentence
; Selects a random sentence for the given difficulty and copies it into
; the caller-provided buffer.
;
; Parameters:
;   difficulty [EBP+8]  : 1=Easy  2=Medium  3=Hard
;   pBuf       [EBP+12] : pointer to char buffer  (caller owns, min 128 bytes)
;   bufLen     [EBP+16] : size of buffer in bytes
;
; Returns EAX = characters written (not including null).
;
; WHY LEA IS USED INSTEAD OF A POINTER TABLE:
;   LEA resolves to the actual virtual address of the symbol at runtime,
;   after the OS has applied the DLL's base relocation.  This is always
;   correct regardless of ASLR.  Storing OFFSET values in a DWORD table
;   gives RVAs (image-relative), not VAs -- reading from an RVA as a
;   pointer causes an immediate access violation.
;
; C#: static extern int TST_GetSentence(int difficulty, IntPtr pBuf, int bufLen);
; ============================================================================
TST_GetSentence PROC USES ebx esi edi, \
    difficulty:DWORD, pBuf:DWORD, bufLen:DWORD

    ; ── Pick random index 0-4 ─────────────────────────────────────────────
    mov   ecx, 5
    call  LCG_Range         ; EAX = 0..4
    mov   ebx, eax          ; EBX = index (preserved across subsequent calls
                            ;       because USES ebx saves/restores it for us
                            ;       but we need it live until gsCopy -- that
                            ;       is fine, USES restores AFTER ret, not here)

    ; ── Dispatch on difficulty ────────────────────────────────────────────
    mov   eax, difficulty
    cmp   eax, 1
    je    gsEasy
    cmp   eax, 2
    je    gsMedium
    ; default: Hard

    ; ── Hard sentences ────────────────────────────────────────────────────
    cmp   ebx, 0
    jne   gsH1check
    lea   esi, hd0
    jmp   gsCopy
gsH1check:
    cmp   ebx, 1
    jne   gsH2check
    lea   esi, hd1
    jmp   gsCopy
gsH2check:
    cmp   ebx, 2
    jne   gsH3check
    lea   esi, hd2
    jmp   gsCopy
gsH3check:
    cmp   ebx, 3
    jne   gsH4
    lea   esi, hd3
    jmp   gsCopy
gsH4:
    lea   esi, hd4
    jmp   gsCopy

    ; ── Easy sentences ────────────────────────────────────────────────────
gsEasy:
    cmp   ebx, 0
    jne   gsE1check
    lea   esi, ez0
    jmp   gsCopy
gsE1check:
    cmp   ebx, 1
    jne   gsE2check
    lea   esi, ez1
    jmp   gsCopy
gsE2check:
    cmp   ebx, 2
    jne   gsE3check
    lea   esi, ez2
    jmp   gsCopy
gsE3check:
    cmp   ebx, 3
    jne   gsE4
    lea   esi, ez3
    jmp   gsCopy
gsE4:
    lea   esi, ez4
    jmp   gsCopy

    ; ── Medium sentences ──────────────────────────────────────────────────
gsMedium:
    cmp   ebx, 0
    jne   gsMd1check
    lea   esi, md0
    jmp   gsCopy
gsMd1check:
    cmp   ebx, 1
    jne   gsMd2check
    lea   esi, md1
    jmp   gsCopy
gsMd2check:
    cmp   ebx, 2
    jne   gsMd3check
    lea   esi, md2
    jmp   gsCopy
gsMd3check:
    cmp   ebx, 3
    jne   gsMd4
    lea   esi, md3
    jmp   gsCopy
gsMd4:
    lea   esi, md4

    ; ── Copy into caller's buffer ──────────────────────────────────────────
gsCopy:
    mov   edi, pBuf
    mov   ecx, bufLen
    call  CopyStr           ; EAX = chars written -- this is our return value
    ret                     ; USES restores EBX ESI EDI, then RET cleans stack
TST_GetSentence ENDP

; ============================================================================
; EXPORT: TST_CalcWPM
; WPM = (charCount * 12) / elapsedSec
; Minimum elapsedSec = 1 to prevent divide-by-zero.
; C#: static extern int TST_CalcWPM(int charCount, int elapsedSec);
; ============================================================================
TST_CalcWPM PROC USES ebx, charCount:DWORD, elapsedSec:DWORD
    mov   ecx, elapsedSec
    cmp   ecx, 0
    jne   cwOK
    mov   ecx, 1
cwOK:
    mov   eax, charCount
    mov   ebx, 12
    mul   ebx               ; EDX:EAX = charCount * 12
    xor   edx, edx
    div   ecx               ; EAX = WPM
    ret
TST_CalcWPM ENDP

; ============================================================================
; EXPORT: TST_CalcAccuracy
; Returns accuracy as integer 0-100.
; Stores g_correctChars / g_typedLen / g_origLen for TST_CountMistakes.
;
; mode 1 (Normal/Live): denominator = origLen
; mode 2 (Countdown)  : denominator = typedLen, sentence wraps via MOD
;
; C#: static extern int TST_CalcAccuracy(IntPtr pTyped, IntPtr pOrig, int mode);
; ============================================================================
TST_CalcAccuracy PROC USES ebx esi edi, \
    pTyped:DWORD, pOrig:DWORD, mode:DWORD

    ; Measure original sentence length
    mov   esi, pOrig
    call  MyStrLen
    mov   g_origLen, eax

    ; Measure typed input length
    mov   esi, pTyped
    call  MyStrLen
    mov   g_typedLen, eax

    ; Guards
    cmp   g_origLen, 0
    je    caZero
    cmp   g_typedLen, 0
    je    caZeroTyped

    cmp   mode, 2
    je    caCountdown

    ; ── Normal / Live Speed Test ──────────────────────────────────────────
    mov   esi, pOrig
    mov   edi, pTyped
    xor   ecx, ecx          ; correct-char counter
    xor   ebx, ebx          ; index i

caNormLoop:
    mov   al, [esi+ebx]
    cmp   al, 0
    je    caNormDone
    mov   ah, [edi+ebx]
    cmp   ah, 0
    je    caNormDone
    cmp   al, ah
    jne   caNormSkip
    inc   ecx
caNormSkip:
    inc   ebx
    jmp   caNormLoop

caNormDone:
    mov   g_correctChars, ecx
    mov   eax, ecx
    mov   ebx, 100
    mul   ebx
    xor   edx, edx
    mov   ecx, g_origLen
    div   ecx
    ret                     ; EAX = accuracy

    ; ── Countdown ─────────────────────────────────────────────────────────
caCountdown:
    mov   g_correctChars, 0
    mov   esi, pOrig
    mov   edi, pTyped
    xor   ebx, ebx          ; i = 0

caCountdownLoop:
    cmp   ebx, g_typedLen
    jae   caCountdownDone

    mov   eax, ebx
    xor   edx, edx
    mov   ecx, g_origLen
    div   ecx               ; EDX = i mod origLen (sentence position)

    mov   al, [esi+edx]
    mov   ah, [edi+ebx]
    cmp   al, ah
    jne   caCountdownSkip
    inc   DWORD PTR g_correctChars
caCountdownSkip:
    inc   ebx
    jmp   caCountdownLoop

caCountdownDone:
    mov   eax, g_correctChars
    mov   ebx, 100
    mul   ebx
    xor   edx, edx
    mov   ecx, g_typedLen
    div   ecx
    ret

caZeroTyped:
    mov   g_correctChars, 0
    xor   eax, eax
    ret
caZero:
    mov   g_correctChars, 0
    xor   eax, eax
    ret
TST_CalcAccuracy ENDP

; ============================================================================
; EXPORT: TST_CountMistakes
; Must be called AFTER TST_CalcAccuracy (reuses g_* globals).
; C#: static extern int TST_CountMistakes(IntPtr pTyped, IntPtr pOrig, int mode);
; ============================================================================
TST_CountMistakes PROC USES ebx esi edi, \
    pTyped:DWORD, pOrig:DWORD, mode:DWORD

    cmp   mode, 2
    je    cmCountdown

    ; ── Normal / Live ──────────────────────────────────────────────────────
    mov   esi, pOrig
    mov   edi, pTyped
    xor   ebx, ebx
    xor   ecx, ecx

cmNormLoop:
    mov   al, [esi+ebx]
    mov   ah, [edi+ebx]

    cmp   al, 0
    jne   cmNormHaveOrig
    cmp   ah, 0
    je    cmNormDone
    inc   ecx               ; extra typed chars past sentence end
    inc   ebx
    jmp   cmNormLoop

cmNormHaveOrig:
    cmp   ah, 0
    jne   cmNormCompare
    inc   ecx               ; missing chars -- typed ended early
    inc   ebx
    jmp   cmNormLoop

cmNormCompare:
    cmp   al, ah
    je    cmNormNext
    inc   ecx               ; character mismatch
cmNormNext:
    inc   ebx
    jmp   cmNormLoop

cmNormDone:
    mov   eax, ecx
    ret

    ; ── Countdown ─────────────────────────────────────────────────────────
cmCountdown:
    mov   eax, g_typedLen
    sub   eax, g_correctChars
    jns   cmCdOK
    xor   eax, eax
cmCdOK:
    ret
TST_CountMistakes ENDP

; ============================================================================
; EXPORT: TST_GetRating
; 0=Poor(<20) 1=Average(20-39) 2=Good(40-59) 3=Excellent(60+)
; C#: static extern int TST_GetRating(int wpm);
; ============================================================================
TST_GetRating PROC wpm:DWORD
    mov   eax, wpm
    cmp   eax, 20
    jb    grPoor
    cmp   eax, 40
    jb    grAverage
    cmp   eax, 60
    jb    grGood
    mov   eax, 3            ; Excellent
    ret
grPoor:
    xor   eax, eax          ; Poor
    ret
grAverage:
    mov   eax, 1            ; Average
    ret
grGood:
    mov   eax, 2            ; Good
    ret
TST_GetRating ENDP

END DllMain

; ============================================================================
; END OF FILE: TypingEngine.asm  (v2)
; ============================================================================
