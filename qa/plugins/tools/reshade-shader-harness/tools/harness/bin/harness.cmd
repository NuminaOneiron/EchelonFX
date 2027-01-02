@echo off
rem Cross-platform launcher (Windows). Prefer Bun; otherwise select Node's TS-strip mode.
setlocal
where bun >nul 2>nul
if %errorlevel%==0 (
  bun "%~dp0harness.ts" %*
  exit /b %errorlevel%
)
where node >nul 2>nul
if not %errorlevel%==0 goto missing_runtime
for /f "tokens=1,2 delims=." %%a in ('node -p "process.versions.node"') do (
  set "NODE_MAJOR=%%a"
  set "NODE_MINOR=%%b"
)
if %NODE_MAJOR% GEQ 24 goto node_plain
if %NODE_MAJOR% EQU 23 if %NODE_MINOR% GEQ 6 goto node_plain
if %NODE_MAJOR% EQU 22 if %NODE_MINOR% GEQ 18 goto node_plain
if %NODE_MAJOR% EQU 23 if %NODE_MINOR% LSS 6 goto node_strip
if %NODE_MAJOR% EQU 22 if %NODE_MINOR% GEQ 6 goto node_strip
echo error: Node.js ^>= 22.6 or Bun is required (found %NODE_MAJOR%.%NODE_MINOR%) 1>&2
exit /b 3

:node_plain
node "%~dp0harness.ts" %*
exit /b %errorlevel%

:node_strip
node --experimental-strip-types "%~dp0harness.ts" %*
exit /b %errorlevel%

:missing_runtime
echo error: Bun or Node.js ^>= 22.6 is required 1>&2
exit /b 3
