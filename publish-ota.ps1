[CmdletBinding()]
param(
    [string]$EspProjectPath = (Get-Location).Path,
    [string]$ProductConfigPath,
    [string]$GitHubRepository,
    [ValidateRange(1, 30)] [int]$ActionTimeoutMinutes = 5
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Get-SemanticVersion([string]$Value) {
    if ($Value -notmatch '^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$') { return $null }
    return [System.Version]::Parse("$($Matches[1]).$($Matches[2]).$($Matches[3])")
}

function Test-PathWithinDirectory([string]$FilePath, [string]$DirectoryPath) {
    $fileFullPath = [System.IO.Path]::GetFullPath($FilePath)
    $directoryFullPath = [System.IO.Path]::GetFullPath($DirectoryPath).TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar
    return $fileFullPath.StartsWith($directoryFullPath, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-RemoteManifest([string]$GhPath, [string]$Repository, [string]$FileName) {
    try {
        $response = & $GhPath api "repos/$Repository/contents/$FileName" 2>&1
        $exitCode = $LASTEXITCODE
    } catch {
        $response = @($_.Exception.Message)
        $exitCode = 1
    }
    if ($exitCode -ne 0) {
        $message = $response -join ' '
        if ($message -match '(?i)(not found|404)') { return $null }
        throw "No se pudo leer $FileName de GitHub: $message"
    }
    $apiObject = ConvertFrom-Json -InputObject ($response -join [Environment]::NewLine)
    if ($apiObject.encoding -ne 'base64' -or [string]::IsNullOrWhiteSpace($apiObject.content)) {
        throw "GitHub devolvió $FileName vacío o con formato inesperado."
    }
    $jsonText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($apiObject.content))
    return ConvertFrom-Json -InputObject $jsonText
}

function Get-IdfPythonEnvironment([string[]]$ToolsRoots) {
    $required = 'tree-sitter-c freertos-gdb esptool esp-idf-nvs-partition-gen esp-idf-panic-decoder esp-idf-monitor esp-idf-size pyelftools idf-component-manager psutil tree-sitter esp-idf-kconfig pyclang esp-coredump click cryptography construct pyserial pyparsing'
    $pythonCode = "import importlib.metadata as m; [m.version(x) for x in '$required'.split()]"
    foreach ($root in ($ToolsRoots | Where-Object { $_ } | Select-Object -Unique)) {
        $pythonEnvRoot = Join-Path $root 'python_env'
        if (-not (Test-Path -LiteralPath $pythonEnvRoot -PathType Container)) { continue }
        foreach ($environment in (Get-ChildItem -LiteralPath $pythonEnvRoot -Directory -ErrorAction SilentlyContinue)) {
            $pythonExe = Join-Path $environment.FullName 'Scripts\python.exe'
            if (-not (Test-Path -LiteralPath $pythonExe -PathType Leaf)) { continue }
            & $pythonExe -c $pythonCode 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { return [pscustomobject]@{ ToolsRoot = $root; Python = $pythonExe } }
        }
    }
    return $null
}

function Get-AssetName([string]$Pattern, [string]$ModelName, [string]$TargetName, [string]$VersionText) {
    return $Pattern.Replace('{model}', $ModelName).Replace('{target}', $TargetName).Replace('{version}', $VersionText)
}

$projectPath = (Resolve-Path -LiteralPath $EspProjectPath).Path
$otaRepositoryPath = $PSScriptRoot
$descriptionPath = Join-Path $projectPath 'build\project_description.json'
$sdkconfigPath = Join-Path $projectPath 'sdkconfig'
$versionFile = Join-Path $projectPath 'version.txt'
if (-not (Test-Path -LiteralPath $descriptionPath -PathType Leaf)) { throw 'Compila el proyecto una vez para generar build/project_description.json.' }
if (-not (Test-Path -LiteralPath $sdkconfigPath -PathType Leaf)) { throw "No existe sdkconfig en $projectPath." }
$description = Get-Content -LiteralPath $descriptionPath -Raw | ConvertFrom-Json
$model = [string]$description.project_name
$target = [string]$description.target
if ($model -notmatch '^[A-Za-z0-9_.-]{1,31}$' -or $target -notmatch '^esp32[a-z0-9]+$') {
    throw "No pude identificar un proyecto ESP-IDF válido (modelo '$model', destino '$target')."
}

if ([string]::IsNullOrWhiteSpace($ProductConfigPath)) { $ProductConfigPath = Join-Path $projectPath '.ota-publisher.json' }
if (-not (Test-Path -LiteralPath $ProductConfigPath -PathType Leaf)) {
    throw "Este proyecto aún no está configurado para publicación OTA. Falta $ProductConfigPath. Primero habilita particiones OTA A/B, rollback y el cliente OTA del firmware; luego define aquí el repositorio y manifiesto del producto."
}
$product = Get-Content -LiteralPath $ProductConfigPath -Raw | ConvertFrom-Json
foreach ($requiredProperty in @('githubRepository', 'manifestFile', 'releaseTagPrefix', 'assetNamePattern', 'target')) {
    if ([string]::IsNullOrWhiteSpace([string]$product.$requiredProperty)) { throw "Falta '$requiredProperty' en $ProductConfigPath." }
}
if ([string]$product.target -cne $target) { throw "El perfil OTA es para $($product.target), pero el proyecto compilado es $target." }
if ($product.githubRepository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'githubRepository debe tener formato OWNER/REPOSITORY.' }
if ([string]$product.manifestFile -notmatch '^[A-Za-z0-9_.-]+\.json$') { throw 'manifestFile debe ser un nombre .json sin rutas.' }
if ([string]$product.releaseTagPrefix -notmatch '^[A-Za-z0-9_.-]+$') { throw 'releaseTagPrefix contiene caracteres no permitidos.' }
if ([string]$product.assetNamePattern -notmatch '^[A-Za-z0-9_.{}-]+\.bin$') { throw 'assetNamePattern debe producir un nombre .bin sin rutas.' }

if ([string]::IsNullOrWhiteSpace($GitHubRepository)) { $GitHubRepository = [string]$product.githubRepository }
if ($GitHubRepository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { throw 'GitHubRepository debe tener formato OWNER/REPOSITORY.' }
$manifestFile = [string]$product.manifestFile
$tagPrefix = [string]$product.releaseTagPrefix
$manifestUrl = "https://raw.githubusercontent.com/$GitHubRepository/main/$manifestFile"
if ($manifestUrl.Length -ge 200) { throw 'La URL del manifiesto excede el límite OTA de 200 caracteres.' }

$sdkconfigText = [System.IO.File]::ReadAllText($sdkconfigPath)
if ($product.requireRollback -eq $true) {
    if ($sdkconfigText -notmatch '(?m)^CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y\s*$') {
        throw 'La publicación se detuvo: habilita CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE para rollback OTA.'
    }
    $partitionNameMatch = [regex]::Match($sdkconfigText, '(?m)^CONFIG_PARTITION_TABLE_FILENAME="([^"]+)"\s*$')
    if (-not $partitionNameMatch.Success) { throw 'No pude identificar el archivo de particiones OTA configurado.' }
    $partitionPath = Join-Path $projectPath $partitionNameMatch.Groups[1].Value
    if (-not (Test-Path -LiteralPath $partitionPath -PathType Leaf)) { throw "No existe la tabla de particiones: $partitionPath" }
    $partitionText = [System.IO.File]::ReadAllText($partitionPath)
    foreach ($partitionPattern in @(
        '(?im)^\s*otadata\s*,\s*data\s*,\s*ota\s*,',
        '(?im)^\s*ota_0\s*,\s*app\s*,\s*ota_0\s*,',
        '(?im)^\s*ota_1\s*,\s*app\s*,\s*ota_1\s*,'
    )) {
        if ($partitionText -notmatch $partitionPattern) { throw 'La tabla de particiones debe incluir otadata, ota_0 y ota_1.' }
    }
}
if (-not [string]::IsNullOrWhiteSpace([string]$product.manifestConfigKey)) {
    $keyPattern = '(?m)^' + [regex]::Escape([string]$product.manifestConfigKey) + '="([^"]*)"\s*$'
    $manifestSetting = [regex]::Match($sdkconfigText, $keyPattern)
    if (-not $manifestSetting.Success -or $manifestSetting.Groups[1].Value -cne $manifestUrl) {
        throw "Configura $($product.manifestConfigKey) en menuconfig como $manifestUrl y vuelve a compilar."
    }
}

if ($product.requireSignedFirmware -eq $true) {
    $signingKeyMatch = [regex]::Match($sdkconfigText, '(?m)^CONFIG_SECURE_BOOT_SIGNING_KEY="([^"]+)"\s*$')
    if ($sdkconfigText -notmatch '(?m)^CONFIG_SECURE_BOOT_BUILD_SIGNED_BINARIES=y\s*$' -or -not $signingKeyMatch.Success) {
        throw 'Este producto requiere imágenes firmadas y sdkconfig no configura la firma de Secure Boot.'
    }
    $signingKeyText = $signingKeyMatch.Groups[1].Value.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
    if ([System.IO.Path]::IsPathRooted($signingKeyText)) { $signingKeyCandidate = [System.IO.Path]::GetFullPath($signingKeyText) }
    else { $signingKeyCandidate = [System.IO.Path]::GetFullPath((Join-Path $projectPath $signingKeyText)) }
    if (-not (Test-Path -LiteralPath $signingKeyCandidate -PathType Leaf)) { throw "No existe la clave de firma configurada: $signingKeyCandidate" }
    if ((Test-PathWithinDirectory $signingKeyCandidate $projectPath) -or (Test-PathWithinDirectory $signingKeyCandidate $otaRepositoryPath)) {
        throw 'La clave privada debe permanecer fuera de los proyectos ESP y OTA.'
    }
    Write-Host "Clave de firma verificada fuera de los repositorios: $signingKeyCandidate"
}

if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw "Crea version.txt en el proyecto con versión MAJOR.MINOR.PATCH: $versionFile" }
$packageScript = Join-Path $otaRepositoryPath 'package-release.ps1'
if (-not (Test-Path -LiteralPath $packageScript -PathType Leaf)) { throw "No se encontró $packageScript" }

# Usa la sesión de GitHub CLI del usuario incluso cuando se ejecuta desde la terminal ESP-IDF.
if (-not $env:GH_CONFIG_DIR) {
    $standardGhConfig = Join-Path $env:APPDATA 'GitHub CLI'
    if (Test-Path -LiteralPath (Join-Path $standardGhConfig 'hosts.yml') -PathType Leaf) { $env:GH_CONFIG_DIR = $standardGhConfig }
}
$portableGh = Join-Path $env:LOCALAPPDATA 'Programs\GitHubCLI\bin\gh.exe'
$ghCandidates = @()
if (Test-Path -LiteralPath $portableGh -PathType Leaf) { $ghCandidates += $portableGh }
$ghCandidates += Get-Command gh.exe -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source } | Where-Object { $_ }
$ghCandidates = @($ghCandidates | Select-Object -Unique)
if ($ghCandidates.Count -eq 0) { throw 'Falta GitHub CLI. Instálalo desde https://cli.github.com/.' }

$owner = ($GitHubRepository -split '/', 2)[0]
$ghPath = $null
$account = $null
$wrongGhPath = $null
$wrongAccount = $null
foreach ($candidateGh in $ghCandidates) {
    try {
        $candidateAccountResult = & $candidateGh api user --jq .login 2>$null
        $candidateExitCode = $LASTEXITCODE
    } catch { $candidateAccountResult = @(); $candidateExitCode = 1 }
    if ($candidateExitCode -ne 0) { continue }
    $candidateAccount = ($candidateAccountResult -join '').Trim()
    if ($candidateAccount -ceq $owner) { $ghPath = $candidateGh; $account = $candidateAccount; break }
    if ($candidateAccount -and -not $wrongAccount) { $wrongGhPath = $candidateGh; $wrongAccount = $candidateAccount }
}
if (-not $ghPath) {
    if ($wrongAccount) { throw "GitHub CLI usa '$wrongAccount'; cambia a '$owner' con: & '$wrongGhPath' auth switch --user $owner" }
    $ghPath = $ghCandidates[0]
    throw "Autoriza GitHub CLI como '$owner' con: & '$ghPath' auth login --hostname github.com --web --git-protocol https"
}

$remoteWorkflowResult = & $ghPath api "repos/$GitHubRepository/contents/.github/workflows/publish-manifest.yml?ref=main" 2>&1
if ($LASTEXITCODE -ne 0) { throw "No se pudo verificar el workflow OTA remoto: $($remoteWorkflowResult -join ' ')" }
$remoteWorkflowObject = ConvertFrom-Json -InputObject ($remoteWorkflowResult -join [Environment]::NewLine)
if ($remoteWorkflowObject.encoding -ne 'base64' -or [string]::IsNullOrWhiteSpace($remoteWorkflowObject.content)) { throw 'GitHub devolvió el workflow OTA vacío.' }
$remoteWorkflowText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($remoteWorkflowObject.content))
foreach ($marker in @('ota-release.json', 'manifest_file', 'firmware_sha256', 'release_tag_prefix')) {
    if (-not $remoteWorkflowText.Contains($marker)) { throw 'El workflow remoto aún no soporta metadatos por producto; sincroniza primero el repositorio OTA.' }
}

$releaseListRaw = & $ghPath release list --repo $GitHubRepository --exclude-drafts --exclude-pre-releases --limit 100 --json tagName 2>&1
if ($LASTEXITCODE -ne 0) { throw "No se pudieron consultar los Releases: $($releaseListRaw -join ' ')" }
$releaseList = ConvertFrom-Json -InputObject ($releaseListRaw -join [Environment]::NewLine)
$latestReleaseVersion = $null
foreach ($release in @($releaseList)) {
    $releaseTag = [string]$release.tagName
    if (-not $releaseTag.StartsWith($tagPrefix, [System.StringComparison]::Ordinal)) { continue }
    $candidate = Get-SemanticVersion $releaseTag.Substring($tagPrefix.Length)
    if ($candidate -and (-not $latestReleaseVersion -or $candidate -gt $latestReleaseVersion)) { $latestReleaseVersion = $candidate }
}
$currentManifest = Get-RemoteManifest -GhPath $ghPath -Repository $GitHubRepository -FileName $manifestFile
$manifestVersion = $null
if ($currentManifest) {
    $manifestVersion = Get-SemanticVersion ([string]$currentManifest.version)
    if (-not $manifestVersion) { throw "La versión de $manifestFile no es válida: $($currentManifest.version)" }
}
if ($latestReleaseVersion -and (-not $manifestVersion -or $manifestVersion -ne $latestReleaseVersion)) {
    throw "GitHub está desincronizado para ${target}: último Release $latestReleaseVersion, manifiesto $($currentManifest.version). Corrige Actions antes de publicar."
}
if (-not $latestReleaseVersion -and $manifestVersion) { throw "Existe $manifestFile sin un Release correspondiente; revisa Actions antes de publicar." }

$currentVersionText = (Get-Content -LiteralPath $versionFile -Raw).Trim()
$currentProjectVersion = Get-SemanticVersion $currentVersionText
if (-not $currentProjectVersion) { throw "version.txt debe ser MAJOR.MINOR.PATCH; contiene '$currentVersionText'." }
if (-not $latestReleaseVersion -or $currentProjectVersion -gt $latestReleaseVersion) { $version = $currentProjectVersion.ToString(3) }
else {
    if ($latestReleaseVersion.Build -ge [int]::MaxValue) { throw 'El número de parche alcanzó el límite.' }
    $version = ([System.Version]::new($latestReleaseVersion.Major, $latestReleaseVersion.Minor, $latestReleaseVersion.Build + 1)).ToString(3)
}
$tag = "$tagPrefix$version"
$assetName = Get-AssetName -Pattern ([string]$product.assetNamePattern) -ModelName $model -TargetName $target -VersionText $version
if ($assetName -notmatch '^[A-Za-z0-9_.-]+\.bin$') { throw "El patrón produjo un nombre de binario no válido: $assetName" }
$checksumAssetName = "$assetName.sha256"
$metadataAssetName = 'ota-release.json'
$expectedAssetUrl = "https://github.com/$GitHubRepository/releases/download/$tag/$assetName"
if ($expectedAssetUrl.Length -ge 200) { throw 'La URL del firmware excede el límite OTA de 200 caracteres.' }

$existingReleaseResult = @()
$existingReleaseCode = 1
try { $existingReleaseResult = & $ghPath release view $tag --repo $GitHubRepository --json isDraft,tagName 2>$null; $existingReleaseCode = $LASTEXITCODE }
catch { $existingReleaseResult = @(); $existingReleaseCode = 1 }
$resumeDraft = $false
if ($existingReleaseCode -eq 0) {
    $existingRelease = ConvertFrom-Json -InputObject ($existingReleaseResult -join [Environment]::NewLine)
    if (-not $existingRelease.isDraft) { throw "El Release $tag ya está publicado; sincroniza primero el manifiesto." }
    $resumeDraft = $true
}

$originalVersionContents = [System.IO.File]::ReadAllText($versionFile)
$versionFileChanged = $currentVersionText -cne $version
if ($versionFileChanged) {
    [System.IO.File]::WriteAllText($versionFile, "$version`r`n", $utf8NoBom)
    Write-Host "Versión del proyecto: $currentVersionText -> $version"
} else { Write-Host "Versión del proyecto: $version" }

$releasePublished = $false
try {
    $idfPathCandidates = @([string]$description.idf_path, $env:IDF_PATH, 'C:\esp\v5.4.4\esp-idf')
    $idfPath = $idfPathCandidates | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'export.ps1') -PathType Leaf) } | Select-Object -First 1
    if (-not $idfPath) { throw 'No encontré ESP-IDF. Configura IDF_PATH o abre el terminal ESP-IDF.' }
    $toolsCandidates = @($env:IDF_TOOLS_PATH, 'C:\Espressif', 'C:\idf-tools', (Join-Path $env:USERPROFILE '.espressif'))
    $idfPython = Get-IdfPythonEnvironment -ToolsRoots $toolsCandidates
    if (-not $idfPython) { throw 'No encontré el entorno Python de ESP-IDF requerido.' }
    $env:IDF_PATH = $idfPath
    $env:IDF_TOOLS_PATH = $idfPython.ToolsRoot

    Push-Location $projectPath
    try {
        . (Join-Path $idfPath 'export.ps1')
        if (-not (Get-Command idf.py -ErrorAction SilentlyContinue)) { throw 'ESP-IDF no expuso idf.py después de export.ps1.' }
        $activePython = Join-Path $env:IDF_PYTHON_ENV_PATH 'Scripts\python.exe'
        $cmakeCache = Join-Path $projectPath 'build\CMakeCache.txt'
        if (Test-Path -LiteralPath $cmakeCache -PathType Leaf) {
            $pythonCacheLine = Get-Content -LiteralPath $cmakeCache | Where-Object { $_ -match '^PYTHON:FILEPATH=' } | Select-Object -First 1
            if ($pythonCacheLine) {
                $configuredPython = $pythonCacheLine -replace '^PYTHON:FILEPATH=', ''
                if (-not [string]::Equals([System.IO.Path]::GetFullPath($configuredPython), [System.IO.Path]::GetFullPath($activePython), [System.StringComparison]::OrdinalIgnoreCase)) {
                    Write-Host 'El caché usa otro Python; limpiando solo los artefactos build.'
                    idf.py fullclean
                    if ($LASTEXITCODE -ne 0) { throw "idf.py fullclean falló ($LASTEXITCODE)." }
                }
            }
        }
        idf.py reconfigure
        if ($LASTEXITCODE -ne 0) { throw "idf.py reconfigure falló ($LASTEXITCODE)." }
        idf.py build
        if ($LASTEXITCODE -ne 0) { throw "idf.py build falló ($LASTEXITCODE)." }
    } finally { Pop-Location }

    $builtDescription = Get-Content -LiteralPath $descriptionPath -Raw | ConvertFrom-Json
    if ([string]$builtDescription.project_version -cne $version) { throw "El binario dice versión $($builtDescription.project_version), no $version." }
    if ([string]$builtDescription.project_name -cne $model -or [string]$builtDescription.target -cne $target) { throw 'El proyecto o chip cambió durante la compilación; cancelo la publicación.' }
    $sdkconfigText = [System.IO.File]::ReadAllText($sdkconfigPath)
    if (-not [string]::IsNullOrWhiteSpace([string]$product.manifestConfigKey)) {
        $keyPattern = '(?m)^' + [regex]::Escape([string]$product.manifestConfigKey) + '="([^"]*)"\s*$'
        $manifestSetting = [regex]::Match($sdkconfigText, $keyPattern)
        if (-not $manifestSetting.Success -or $manifestSetting.Groups[1].Value -cne $manifestUrl) { throw 'La configuración OTA cambió durante la compilación; revisa el manifiesto del proyecto.' }
    }
    $binaryPath = Join-Path $projectPath ("build\$model.bin")
    if (-not (Test-Path -LiteralPath $binaryPath -PathType Leaf) -or (Get-Item -LiteralPath $binaryPath).Length -eq 0) { throw "No se generó $binaryPath." }

    & $packageScript -EspProjectPath $projectPath -Version $version -GitHubRepository $GitHubRepository -ManifestFile $manifestFile -ReleaseTag $tag -ReleaseTagPrefix $tagPrefix -AssetName $assetName
    if ($LASTEXITCODE -ne 0) { throw "El empaquetador falló ($LASTEXITCODE)." }
    $distPath = Join-Path (Join-Path $otaRepositoryPath 'dist') "$model-$target"
    $assetPath = Join-Path $distPath $assetName
    $checksumPath = Join-Path $distPath $checksumAssetName
    $metadataPath = Join-Path $distPath $metadataAssetName
    foreach ($path in @($assetPath, $checksumPath, $metadataPath)) { if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "No se generó el asset $path." } }
    $localManifest = Get-Content -LiteralPath (Join-Path $distPath $manifestFile) -Raw | ConvertFrom-Json
    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json
    $localChecksum = (Get-Content -LiteralPath $checksumPath -Raw).Trim()
    if ([string]$localManifest.version -cne $version -or [string]$localManifest.url -cne $expectedAssetUrl -or
        [string]$localManifest.model -cne $model -or [string]$localManifest.target -cne $target -or
        [string]$localManifest.sha256 -notmatch '^[A-Fa-f0-9]{64}$' -or $localChecksum -cne [string]$localManifest.sha256 -or
        [string]$metadata.release_tag -cne $tag -or [string]$metadata.manifest_file -cne $manifestFile) {
        throw 'El manifiesto o metadata local no coincide con la versión, modelo, destino y checksum del binario.'
    }

    if (-not $resumeDraft) {
        & $ghPath release create $tag $assetPath $checksumPath $metadataPath --draft --repo $GitHubRepository --title "$model $target OTA $tag" --notes "Firmware $model para $target, compilado desde VS Code." --target main
        if ($LASTEXITCODE -ne 0) { throw "No se pudo crear el borrador del Release $tag." }
    } else {
        Write-Host "Reanudando el borrador $tag y reemplazando sus assets."
        & $ghPath release upload $tag $assetPath $checksumPath $metadataPath --clobber --repo $GitHubRepository
        if ($LASTEXITCODE -ne 0) { throw "No se pudieron cargar los assets del borrador $tag." }
    }
    $draftRaw = & $ghPath release view $tag --repo $GitHubRepository --json isDraft,assets 2>&1
    if ($LASTEXITCODE -ne 0) { throw "No se pudo verificar el borrador $tag." }
    $draft = ConvertFrom-Json -InputObject ($draftRaw -join [Environment]::NewLine)
    $assetChecks = @(
        @{ Name = $assetName; Path = $assetPath },
        @{ Name = $checksumAssetName; Path = $checksumPath },
        @{ Name = $metadataAssetName; Path = $metadataPath }
    )
    if (-not $draft.isDraft) { throw "El Release $tag dejó de ser borrador antes de la validación." }
    foreach ($check in $assetChecks) {
        $found = @($draft.assets) | Where-Object { $_.name -ceq $check.Name } | Select-Object -First 1
        if (-not $found -or [long]$found.size -ne (Get-Item -LiteralPath $check.Path).Length) { throw "El borrador no contiene $($check.Name) completo." }
    }

    $releaseStarted = [DateTimeOffset]::UtcNow
    & $ghPath release edit $tag --repo $GitHubRepository --draft=false --latest
    if ($LASTEXITCODE -ne 0) {
        $afterPublish = & $ghPath release view $tag --repo $GitHubRepository --json isDraft 2>$null
        if ($LASTEXITCODE -ne 0 -or (ConvertFrom-Json -InputObject ($afterPublish -join [Environment]::NewLine)).isDraft) { throw "No se pudo publicar $tag; el borrador queda para reintentar." }
    }
    $releasePublished = $true
    Write-Host "Release $tag publicado. Esperando validación del manifiesto $manifestFile..."
    $deadline = [DateTimeOffset]::UtcNow.AddMinutes($ActionTimeoutMinutes)
    $workflowRun = $null
    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        $runsRaw = & $ghPath api "repos/$GitHubRepository/actions/workflows/publish-manifest.yml/runs?event=release&per_page=20" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "No se pudieron consultar Actions: $($runsRaw -join ' ')" }
        $runs = ConvertFrom-Json -InputObject ($runsRaw -join [Environment]::NewLine)
        $workflowRun = @($runs.workflow_runs) | Where-Object { $_.event -eq 'release' -and (([DateTime]$_.created_at).ToUniversalTime() -ge $releaseStarted.UtcDateTime.AddMinutes(-2)) } | Sort-Object created_at -Descending | Select-Object -First 1
        if ($workflowRun -and $workflowRun.status -eq 'completed') {
            if ($workflowRun.conclusion -ne 'success') { throw "Falló Actions: $($workflowRun.html_url). El manifiesto anterior sigue activo." }
            break
        }
        Start-Sleep -Seconds 5
    }
    if (-not $workflowRun -or $workflowRun.status -ne 'completed') { throw "Release publicado; Actions sigue en curso. Revisa https://github.com/$GitHubRepository/actions/workflows/publish-manifest.yml" }
    $updatedManifest = Get-RemoteManifest -GhPath $ghPath -Repository $GitHubRepository -FileName $manifestFile
    if (-not $updatedManifest -or [string]$updatedManifest.version -cne $version -or [string]$updatedManifest.url -cne $expectedAssetUrl -or
        [string]$updatedManifest.model -cne $model -or [string]$updatedManifest.target -cne $target -or [string]$updatedManifest.sha256 -cne [string]$localManifest.sha256) {
        throw "Actions terminó, pero $manifestFile no apunta a $tag. Revisa el workflow remoto."
    }
    Write-Host "Publicación confirmada: $tag ($model / $target)."
    Write-Host "Manifiesto confirmado: $manifestUrl"
    Write-Host 'El ESP descargará esta versión al iniciar o en su próxima revisión OTA.'
} catch {
    if ($versionFileChanged -and -not $releasePublished) {
        $tagExists = $false
        $null = & $ghPath release view $tag --repo $GitHubRepository --json isDraft 2>$null
        if ($LASTEXITCODE -eq 0) { $tagExists = $true }
        if (-not $tagExists) {
            [System.IO.File]::WriteAllText($versionFile, $originalVersionContents, $utf8NoBom)
            Write-Warning 'Falló antes de crear un Release; restauré version.txt.'
        } else { Write-Warning "Conservé version.txt porque el borrador $tag puede reintentarse." }
    }
    throw
}
