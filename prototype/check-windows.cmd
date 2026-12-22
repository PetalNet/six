@echo off
rem check-windows.cmd [native^|wsl] checks .out\six.exe on Windows. It builds in a
rem temporary directory, which it keeps if the check fails.
setlocal
set "six=%~dp0.out\six.exe"
set "work=%~dp0.out\six test %RANDOM%"
if not "%~1"=="" set "SIX_WINDOWS_ACTIONS=%~1"
mkdir "%work%" || exit /b 1
pushd "%work%" || exit /b 1

echo == six package
"%six%" init sample || goto fail
cd app || goto fail
"%six%" lock || goto fail
"%six%" fetch || goto fail
"%six%" package --locked || goto fail
cd ..
"%six%" package --frozen >warm.log || goto fail
find "cache hit sample@0.1.0" warm.log || goto fail
for /d %%D in (.out\store\*) do if exist "%%D\result.exe" "%%D\result.exe" >hello.log 2>&1
find "Hello, Six!" hello.log || goto fail

echo == six build
mkdir plan || goto fail
cd plan || goto fail
copy "%~dp0examples\windows\plan.roc" . >nul || goto fail
copy "%~dp0six.json" . >nul || goto fail
xcopy /e /i /q "%~dp0packages" packages >nul || goto fail
"%six%" build || goto fail
"%six%" build >warm.log || goto fail
find "cache hit //packages:welcome@1.0.0:" warm.log || goto fail
find "building //packages" warm.log >nul && goto fail
for /d %%D in (.out\store\*) do call :try "%%D\result"
find "Hello, world!" hello.log || goto fail

rem pnpm needs Linux tools, and a node_modules whose links the store keeps.
if /i not "%SIX_WINDOWS_ACTIONS%"=="wsl" goto passed
echo == six build with pnpm
cd ..
mkdir node || goto fail
cd node || goto fail
copy "%~dp0examples\windows\pnpm.roc" plan.roc >nul || goto fail
xcopy /e /i /q "%~dp0examples\pnpm" pnpm >nul || goto fail
"%six%" build || goto fail
"%six%" build >warm.log || goto fail
find "cache hit //pnpm:start:" warm.log || goto fail
find "building //pnpm" warm.log >nul && goto fail
type nul >hello.log
for /d %%D in (.out\store\*) do if exist "%%D\log" type "%%D\log" >>hello.log
find "Hello, pnpm!" hello.log || goto fail

:passed
popd
rmdir /s /q "%work%"
echo Check passed
exit /b 0

:try
rem The program is the only result that starts with MZ.
if not exist "%~1" exit /b 0
findstr /b /m "MZ" "%~1" >nul 2>&1 || exit /b 0
copy "%~1" welcome.exe >nul
welcome.exe >hello.log 2>&1
exit /b 0

:fail
popd
echo Check failed in "%work%"
exit /b 1
