@echo off
rem Build the EchelonFX texture resizer and catalog in dependency order.
rem Runtime textures are ordinary files under Textures/EchelonFX.
setlocal
set DIR=%~dp0
set ROOT=%DIR%..\..\..\..
set HARNESS_BIN=%ROOT%\Harness\tools\bin\win32-x64

call "%DIR%..\efx_texresize\build.cmd"
if errorlevel 1 exit /b 1

set OUT=%DIR%efx_catalog.exe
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
if not exist "%ROOT%Shaders\EchelonFX\Tools" mkdir "%ROOT%Shaders\EchelonFX\Tools"
if not exist "%HARNESS_BIN%" mkdir "%HARNESS_BIN%"
rem The catalog self-test uses synthetic fixture roots, so sibling/root
rem discovery cannot find the freshly built resizer. Pin the companion path
rem explicitly for this build-time self-test; normal runtime discovery remains
rem unchanged for the staged catalog/resizer pair.
set "EFX_TEXRESIZE_TOOL=%DIR%..\efx_texresize\efx_texresize.exe"
"%OUT%" --self-test
if errorlevel 1 exit /b 1
copy /y "%OUT%" "%ROOT%Shaders\EchelonFX\Tools\efx_catalog.exe" >nul
if errorlevel 1 exit /b 1
copy /y "%OUT%" "%HARNESS_BIN%\efx_catalog.exe" >nul
if errorlevel 1 exit /b 1
rem The resizer build script staged the matching companion in both locations.
if not exist "%HARNESS_BIN%\efx_texresize.exe" exit /b 2
"%HARNESS_BIN%\efx_texresize.exe" --version
if errorlevel 1 exit /b 1
echo Built and staged matching efx_catalog.exe and efx_texresize.exe
certutil -hashfile "%ROOT%Shaders\EchelonFX\Tools\efx_catalog.exe" SHA256 | findstr /v /i "certutil hash"
