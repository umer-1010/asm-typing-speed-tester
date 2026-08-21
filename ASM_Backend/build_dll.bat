@echo off
echo.
echo === Building TypingEngine.dll ===
echo.
echo [1/2] Assembling...
ml /c /coff /Zi TypingEngine.asm
IF ERRORLEVEL 1 (
    echo [FAILED] Assembly failed.
    pause
    exit /b 1
)
echo [OK] TypingEngine.obj created.
echo.
echo [2/2] Linking...
link /DLL /SUBSYSTEM:WINDOWS /MACHINE:X86 /ENTRY:DllMain /EXPORT:TST_GetSentence /EXPORT:TST_CalcWPM /EXPORT:TST_CalcAccuracy /EXPORT:TST_CountMistakes /EXPORT:TST_GetRating /EXPORT:TST_Randomize /OUT:TypingEngine.dll TypingEngine.obj kernel32.lib
IF ERRORLEVEL 1 (
    echo [FAILED] Link failed.
    pause
    exit /b 1
)
echo [OK] TypingEngine.dll created.
echo.
echo Copying to C# output folders...
IF NOT EXIST "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Debug
et8.0-windows" mkdir "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Debug
et8.0-windows"
IF NOT EXIST "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Release
et8.0-windows" mkdir "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Release
et8.0-windows"
copy /Y TypingEngine.dll "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Debug
et8.0-windows\TypingEngine.dll" >nul 2>&1
copy /Y TypingEngine.dll "..\GUI_Frontend\TypingSpeedTesterGUIin\x86\Release
et8.0-windows\TypingEngine.dll" >nul 2>&1
echo [OK] DLL copied.
echo.
echo === BUILD COMPLETE ===
pause
