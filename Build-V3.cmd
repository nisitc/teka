@echo off
setlocal
set "PSModulePath="
cd /d "%~dp0" || exit /b 1
set "STEP=Check source files"
call :findInstaller vs_BuildTools.exe VS_INSTALLER
call :findInstaller rustup-init.exe RUST_INSTALLER
set "VS=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if not exist "teka\Cargo.lock" goto fail
if not exist "%VS%" goto install
"%VS%" -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | findstr . >nul && goto rust
:install
set "STEP=Verify and install Microsoft C++ Build Tools and Windows SDK"
if not exist "%VS_INSTALLER%" (
    echo Missing vs_BuildTools.exe. Put it next to this script and retry.
    goto fail
)
echo Installing Microsoft C++ Build Tools and Windows SDK...
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$ErrorActionPreference='Stop'; $f=$env:VS_INSTALLER; if((Get-FileHash $f).Hash -ne '83FD908A87523ED6430A7AB69473FF075EE55F04B69D7C6EE0CEE1B9A30AA2F0' -or (Get-AuthenticodeSignature $f).Status -ne 'Valid'){exit 1}"
if errorlevel 1 goto fail
start "" /wait "%VS_INSTALLER%" --wait --passive --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended
if "%errorlevel%"=="3010" goto restart
if errorlevel 1 goto fail
:rust
set "PATH=%USERPROFILE%\.cargo\bin;%PATH%"
where rustup.exe >nul 2>&1 && goto build
set "STEP=Verify and install Rust"
if not exist "%RUST_INSTALLER%" (
    echo Missing rustup-init.exe. Put it next to this script and retry.
    goto fail
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "$ErrorActionPreference='Stop'; if((Get-FileHash $env:RUST_INSTALLER).Hash -ne '0DC87B5146CAE6CC2F7DD73BA0C44D5937CDBB50B3937D6A5BB3B9A8F303876B'){exit 1}"
if errorlevel 1 goto fail
"%RUST_INSTALLER%" -y --profile minimal --default-host x86_64-pc-windows-msvc --default-toolchain stable
if errorlevel 1 goto fail
:build
set "STEP=Build Teka Thai"
cd teka || goto fail
set "CARGO_TARGET_DIR=%CD%\target"
rustup run stable-x86_64-pc-windows-msvc rustc --version >nul 2>&1 || (
    rustup toolchain install stable-x86_64-pc-windows-msvc --profile minimal || goto fail
)
rustup run stable-x86_64-pc-windows-msvc cargo build --locked --release || goto fail
copy /Y "target\release\Teka.exe" "..\Teka-Thai-v3.exe" || goto fail
echo Built "%~dp0Teka-Thai-v3.exe"
pause
exit /b 0
:restart
echo Restart Windows and run this file again.
pause
exit /b 1
:fail
echo Failed: %STEP%. Check the messages above.
pause
exit /b 1

:findInstaller
set "%~2="
for %%D in ("%~dp0." "%~dp0.." "%~dp0..\.." "%USERPROFILE%\Downloads") do (
    if exist "%%~fD\%~1" (
        set "%~2=%%~fD\%~1"
        exit /b 0
    )
)
exit /b 1
