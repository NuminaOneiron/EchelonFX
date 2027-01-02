@echo off
rem Build the EchelonFX catalog and its companion resizer in dependency order.
rem Runtime textures are ordinary files under Textures\EchelonFX.
setlocal
set "DIR=%~dp0"
set "HARNESS_ROOT=%DIR%..\..\.."
set "CODEBASE_ROOT=%HARNESS_ROOT%\..\..\..\.."
set "HARNESS_BIN=%HARNESS_ROOT%\tools\bin\win32-x64"
set "PACK_DIR=%CODEBASE_ROOT%\Shaders\EchelonFX\Tools"

call "%DIR%..\efx_texresize\build.cmd"
if errorlevel 1 exit /b 1

set "OUT=%DIR%efx_catalog.exe"
where cl >nul 2>nul
if %errorlevel%==0 (
    cl /nologo /O2 /W3 /MT /Fe:"%OUT%" "%DIR%efx_catalog.c"
    if errorlevel 1 exit /b 1
    goto :done
)
where gcc >nul 2>nul
if %errorlevel%==0 (
    gcc -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation -o "%OUT%" "%DIR%efx_catalog.c"
    if errorlevel 1 exit /b 1
    goto :done
)
where clang >nul 2>nul
if %errorlevel%==0 (
    clang -std=c99 -O2 -Wall -Wextra -D_DEFAULT_SOURCE -Wno-format-truncation -o "%OUT%" "%DIR%efx_catalog.c"
    if errorlevel 1 exit /b 1
    goto :done
)
where tcc >nul 2>nul
if %errorlevel%==0 (
    tcc -O -o "%OUT%" "%DIR%efx_catalog.c"
    if errorlevel 1 exit /b 1
    goto :done
)
echo No C compiler found (cl/gcc/clang/tcc). 1>&2
exit /b 2

:done
if not exist "%HARNESS_BIN%" mkdir "%HARNESS_BIN%"
set "EFX_TEXRESIZE_TOOL=%HARNESS_BIN%\efx_texresize.exe"
"%OUT%" --self-test
if errorlevel 1 exit /b 1
copy /y "%OUT%" "%HARNESS_BIN%\efx_catalog.exe" >nul
if errorlevel 1 exit /b 1

rem CI preserves the pinned portable release pair; release builds refresh both.
if /I "%EFX_SKIP_PORTABLE_PACKAGE%"=="1" (
    echo CI package opt-out: preserved %PACK_DIR%\efx_catalog.exe and efx_texresize.exe
) else (
    if not exist "%PACK_DIR%" mkdir "%PACK_DIR%"
    copy /y "%HARNESS_BIN%\efx_catalog.exe" "%PACK_DIR%\efx_catalog.exe" >nul
    if errorlevel 1 exit /b 1
    copy /y "%HARNESS_BIN%\efx_texresize.exe" "%PACK_DIR%\efx_texresize.exe" >nul
    if errorlevel 1 exit /b 1
    echo Built and staged matching efx_catalog.exe and efx_texresize.exe
    certutil -hashfile "%PACK_DIR%\efx_catalog.exe" SHA256 | findstr /v /i "certutil hash"
)
