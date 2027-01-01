@echo off
rem Build the EchelonFX lens-dirt texture standardizer on Windows (no
rem dependencies beyond the C runtime). Tries MSVC (cl), gcc, clang and tcc
rem in order. After a successful build the fresh executable is copied to the
rem shipped portable location Shaders\EchelonFX\Tools\efx_texresize.exe.
setlocal
set DIR=%~dp0
set ROOT=%DIR%..\..\..\..\..\..
set OUT=%DIR%efx_texresize.exe
where cl >nul 2>nul
if %errorlevel%==0 (
    cl /nologo /O2 /W3 /MT /Fe:"%OUT%" "%DIR%efx_texresize.c"
    if errorlevel 1 exit /b 1
    goto :done
)
where gcc >nul 2>nul
if %errorlevel%==0 (
    gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation -ffp-contract=off -o "%OUT%" "%DIR%efx_texresize.c" -lm
    if errorlevel 1 exit /b 1
    goto :done
)
where clang >nul 2>nul
if %errorlevel%==0 (
    clang -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation -ffp-contract=off -o "%OUT%" "%DIR%efx_texresize.c" -lm
    if errorlevel 1 exit /b 1
    goto :done
)
where tcc >nul 2>nul
if %errorlevel%==0 (
    tcc -O -o "%OUT%" "%DIR%efx_texresize.c"
    if errorlevel 1 exit /b 1
    goto :done
)
echo No C compiler found. Install Build Tools for VS (cl), MinGW-w64 (gcc), clang or tcc. 1>&2
exit /b 2
:done
echo Built %OUT%
rem Run the executable's own tests before staging any copy.
"%OUT%" --self-test
if errorlevel 1 exit /b 1

rem Always stage the freshly built Harness tool. CI sets the opt-out below
rem so validation never replaces the separately pinned portable release binary.
set PACK_DIR=%ROOT%\Shaders\EchelonFX\Tools
set PACK_EXE=%PACK_DIR%\efx_texresize.exe
set HARNESS_BIN=%ROOT%\qa\integrations\reshade\tools\bin\win32-x64
if not exist "%HARNESS_BIN%" mkdir "%HARNESS_BIN%"
copy /y "%OUT%" "%HARNESS_BIN%\efx_texresize.exe" >nul
if errorlevel 1 exit /b 1
if /I "%EFX_SKIP_PORTABLE_PACKAGE%"=="1" (
    echo CI package opt-out: preserved %PACK_EXE%
    exit /b 0
)
if not exist "%PACK_DIR%" mkdir "%PACK_DIR%"
copy /y "%OUT%" "%PACK_EXE%" >nul
if errorlevel 1 exit /b 1
echo Shipped %PACK_EXE% and %HARNESS_BIN%\efx_texresize.exe
certutil -hashfile "%PACK_EXE%" SHA256 | findstr /v /i "certutil hash"
exit /b 0
