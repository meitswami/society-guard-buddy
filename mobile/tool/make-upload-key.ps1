# Creates the new Google Play upload key for Kutumbika and helps you save it on GitHub.
# The key and its password stay on this computer and in GitHub's secrets. Never send them in a chat.

$ErrorActionPreference = 'Stop'
$folder = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Kutumbika-upload-key'
$key = Join-Path $folder 'upload-keystore.jks'
$certificate = Join-Path $folder 'upload_certificate.pem'
$passwordFile = Join-Path $folder 'password.txt'
$secretsPage = 'https://github.com/meitswami/society-guard-buddy/settings/secrets/actions'

function Find-Keytool {
    $command = Get-Command keytool -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $places = @("$env:JAVA_HOME\bin\keytool.exe",
        "$env:ProgramFiles\Android\Android Studio\jbr\bin\keytool.exe",
        "$env:ProgramFiles\Eclipse Adoptium\*\bin\keytool.exe",
        "$env:ProgramFiles\Java\*\bin\keytool.exe",
        "$env:ProgramFiles\Microsoft\jdk*\bin\keytool.exe")
    foreach ($place in $places) {
        $found = Get-Item $place -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
}

New-Item -ItemType Directory -Force $folder | Out-Null

$keytool = Find-Keytool
if (-not $keytool) {
    Write-Host 'Installing Java, which contains the key tool. Allow it if Windows asks.' -ForegroundColor Cyan
    winget install --id EclipseAdoptium.Temurin.17.JDK -e --accept-package-agreements --accept-source-agreements
    $keytool = Find-Keytool
    if (-not $keytool) { throw 'Java was not found. Install it from https://adoptium.net and run this again.' }
}

if ((Test-Path $key) -and (Test-Path $passwordFile)) {
    Write-Host "Using the key that is already in $folder" -ForegroundColor Cyan
} elseif (Test-Path $key) {
    throw "There is a key in $folder but no password.txt. Move that key somewhere else and run this again."
} else {
    $bytes = New-Object byte[] 24
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    $random.GetBytes($bytes)
    $newPassword = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    [IO.File]::WriteAllText($passwordFile, $newPassword)
    $env:UPLOAD_KEY_PASSWORD = $newPassword
    & $keytool -genkeypair -keystore $key -storetype PKCS12 -alias upload -keyalg RSA -keysize 2048 -validity 10000 `
        '-storepass:env' UPLOAD_KEY_PASSWORD -dname 'CN=Brandzaha Creative Agency, C=IN'
    if ($LASTEXITCODE -ne 0) { throw 'The key could not be created.' }
}

$password = [IO.File]::ReadAllText($passwordFile).Trim()
$env:UPLOAD_KEY_PASSWORD = $password
& $keytool -exportcert -rfc -keystore $key -alias upload '-storepass:env' UPLOAD_KEY_PASSWORD -file $certificate
if ($LASTEXITCODE -ne 0) { throw 'The certificate could not be exported.' }
$env:UPLOAD_KEY_PASSWORD = $null

Write-Host ''
Write-Host "Done. Your files are in $folder" -ForegroundColor Green
Write-Host 'Next: save four secrets on GitHub. Each value is copied for you; it is not shown here.'
Read-Host 'Press Enter to open GitHub' | Out-Null
Start-Process $secretsPage

$secrets = @(
    @('ANDROID_KEYSTORE_BASE64', [Convert]::ToBase64String([IO.File]::ReadAllBytes($key))),
    @('ANDROID_KEYSTORE_PASSWORD', $password),
    @('ANDROID_KEY_ALIAS', 'upload'),
    @('ANDROID_KEY_PASSWORD', $password)
)
foreach ($secret in $secrets) {
    Set-Clipboard -Value $secret[1]
    Write-Host ''
    Write-Host "Click 'New repository secret'. Name: $($secret[0])" -ForegroundColor Yellow
    Write-Host 'Click in the Secret box, press Ctrl+V, then click Add secret.'
    Read-Host 'Press Enter here when it is saved' | Out-Null
}
Set-Clipboard -Value ' '

Write-Host ''
Write-Host 'All four secrets are done.' -ForegroundColor Green
Write-Host 'In Play Console, upload this file when you request the upload key reset:'
Write-Host "  $certificate"
Write-Host 'Keep a copy of the whole folder on a USB stick or private drive. Do not share it.'
