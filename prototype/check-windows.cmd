@echo off
setlocal
set "six=%~dp0.out\six.exe"
set "work=%~dp0.out\six test %RANDOM%"
mkdir "%work%" || exit /b 1
pushd "%work%" || exit /b 1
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
popd
rmdir /s /q "%work%"
exit /b 0
:fail
popd
echo Check failed in "%work%"
exit /b 1
