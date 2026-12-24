[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string]$EspProjectPath,
    [Parameter(Mandatory = $true)] [string]$Version,
    [Parameter(Mandatory = $true)] [string]$GitHubRepository,
    [Parameter(Mandatory = $true)] [string]$ManifestFile,
    [Parameter(Mandatory = $true)] [string]$ReleaseTag,
    [Parameter(Mandatory = $true)] [string]$ReleaseTagPrefix,
    [Parameter(Mandatory = $true)] [string]$AssetName
)

$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$') {
    throw 'Version debe tener formato MAJOR.MINOR.PATCH.'
}
if ($GitHubRepository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
    throw 'GitHubRepository debe tener formato OWNER/REPOSITORY.'
}
if ($ManifestFile -notmatch '^[A-Za-z0-9_.-]+\.json$') { throw 'ManifestFile debe ser un nombre .json sin rutas.' }
if ($AssetName -notmatch '^[A-Za-z0-9_.-]+\.bin$') { throw 'AssetName debe ser un nombre .bin sin rutas.' }

$projectPath = (Resolve-Path -LiteralPath $EspProjectPath).Path
$descriptionFile = Join-Path $projectPath 'build/project_description.json'
$versionFile = Join-Path $projectPath 'version.txt'
if (-not (Test-Path -LiteralPath $descriptionFile -PathType Leaf)) { throw "No existe $descriptionFile. Compila primero." }
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw "No existe version.txt en $projectPath." }
if ((Get-Content -LiteralPath $versionFile -Raw).Trim() -cne $Version) { throw "version.txt no coincide con $Version." }

$description = Get-Content -LiteralPath $descriptionFile -Raw | ConvertFrom-Json
if ([string]$description.project_version -cne $Version) {
    throw "El binario compilado declara la versión '$($description.project_version)', no '$Version'."
}
$model = [string]$description.project_name
$target = [string]$description.target
if ($model -notmatch '^[A-Za-z0-9_.-]{1,31}$' -or $target -notmatch '^esp32[a-z0-9]+$') {
    throw "Identidad ESP-IDF no válida: modelo '$model', destino '$target'."
}

$firmwareFile = Join-Path $projectPath ("build\$model.bin")
if (-not (Test-Path -LiteralPath $firmwareFile -PathType Leaf) -or (Get-Item -LiteralPath $firmwareFile).Length -eq 0) {
    throw "No existe el binario compilado: $firmwareFile"
}
$versionTime = (Get-Item -LiteralPath $versionFile).LastWriteTimeUtc
$firmwareTime = (Get-Item -LiteralPath $firmwareFile).LastWriteTimeUtc
if ($firmwareTime -lt $versionTime) { throw 'El binario es anterior a version.txt. Compila otra vez.' }

$manifestUrl = "https://raw.githubusercontent.com/$GitHubRepository/main/$ManifestFile"
$firmwareUrl = "https://github.com/$GitHubRepository/releases/download/$ReleaseTag/$AssetName"
if ($manifestUrl.Length -ge 200) { throw 'La URL del manifiesto supera el límite OTA (200 caracteres).' }
if ($firmwareUrl.Length -ge 200) { throw 'La URL del firmware supera el límite OTA (200 caracteres).' }

$hash = (Get-FileHash -LiteralPath $firmwareFile -Algorithm SHA256).Hash.ToLowerInvariant()
$manifest = [ordered]@{
    version = $Version
    url = $firmwareUrl
    model = $model
    target = $target
    sha256 = $hash
}
$metadata = [ordered]@{
    schema = 1
    version = $Version
    release_tag = $ReleaseTag
    release_tag_prefix = $ReleaseTagPrefix
    model = $model
    target = $target
    manifest_file = $ManifestFile
    binary_asset = $AssetName
    checksum_asset = "$AssetName.sha256"
    sha256 = $hash
}

$distPath = Join-Path (Join-Path $PSScriptRoot 'dist') "$model-$target"
New-Item -ItemType Directory -Force -Path $distPath | Out-Null
$packagedFirmware = Join-Path $distPath $AssetName
$checksumPath = "$packagedFirmware.sha256"
$metadataPath = Join-Path $distPath 'ota-release.json'
Copy-Item -LiteralPath $firmwareFile -Destination $packagedFirmware -Force
$packagedHash = (Get-FileHash -LiteralPath $packagedFirmware -Algorithm SHA256).Hash.ToLowerInvariant()
if ($packagedHash -cne $hash) { throw 'El SHA-256 del binario empaquetado no coincide con el firmware compilado.' }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($checksumPath, "$hash`n", $utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $distPath $ManifestFile), ($manifest | ConvertTo-Json), $utf8NoBom)
[System.IO.File]::WriteAllText($metadataPath, ($metadata | ConvertTo-Json), $utf8NoBom)

Write-Host "Firmware: $packagedFirmware"
Write-Host "Checksum: $checksumPath"
Write-Host "Metadata: $metadataPath"
Write-Host "Producto: $model / $target; manifiesto: $ManifestFile; SHA-256: $hash"
Write-Host "URL del manifiesto que debe tener el firmware: $manifestUrl"
