@echo off
rem Build the EchelonFX texture standardizer with the available C compiler.
setlocal
set "DIR=%~dp0"
set "HARNESS_ROOT=%DIR%..\..\.."
set "CODEBASE_ROOT=%HARNESS_ROOT%\..\..\..\.."
set "PACK_DIR=%CODEBASE_ROOT%\Shaders\EchelonFX\Tools"
set "OUT=%DIR%efx_texresize.exe"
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
"%OUT%" --self-test
if errorlevel 1 exit /b 1

set "HARNESS_BIN=%HARNESS_ROOT%\tools\bin\win32-x64"
if not exist "%HARNESS_BIN%" mkdir "%HARNESS_BIN%"
copy /y "%OUT%" "%HARNESS_BIN%\efx_texresize.exe" >nul
if errorlevel 1 exit /b 1

rem CI does not replace the separately pinned portable release executable.
if /I "%EFX_SKIP_PORTABLE_PACKAGE%"=="1" (
    echo CI package opt-out: preserved %PACK_DIR%\efx_texresize.exe
    exit /b 0
)
if not exist "%PACK_DIR%" mkdir "%PACK_DIR%"
copy /y "%HARNESS_BIN%\efx_texresize.exe" "%PACK_DIR%\efx_texresize.exe" >nul
if errorlevel 1 exit /b 1
echo Shipped %PACK_DIR%\efx_texresize.exe and %HARNESS_BIN%\efx_texresize.exe
certutil -hashfile "%PACK_DIR%\efx_texresize.exe" SHA256 | findstr /v /i "certutil hash"
exit /b 0
