<#
instalar.ps1 -- descarga una version FIJA de protocol-runners para Windows, verifica sus sumas SHA-256 y ejecuta
preparar-wsl-runners.ps1 (runners Linux en WSL2). Sin administrador.

Uso (PowerShell):
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/jjballestas/protocol-runners/v1.0.0/instalar.ps1))) `
    -Distro UbuntuRunners -Repo https://github.com/OWNER/REPO -Desde 9 -N 2 -Etiqueta equipo2 -Seco
  (quita -Seco para hacerlo de verdad)

Los ficheros quedan en %LOCALAPPDATA%\protocol-runners\<version>. Los parametros son los de preparar-wsl-runners.ps1.
Este lanzador no usa "exit" para no cerrar la ventana de PowerShell desde la que se llama.
#>
[CmdletBinding()]
param(
  [string] $Distro,
  [string] $Repo,
  [int] $Desde,
  [int] $N,
  [string] $Etiqueta,
  [string] $Ubicacion,
  [string] $Imagen,
  [switch] $SinEnergia,
  [switch] $SoloPreparar,
  [switch] $Seco
)
$ErrorActionPreference = 'Stop'
$Version = 'v1.0.0'
$Origen = if ($env:PROTOCOL_RUNNERS_ORIGEN) { $env:PROTOCOL_RUNNERS_ORIGEN } else { "https://raw.githubusercontent.com/jjballestas/protocol-runners/$Version" }
$Destino = Join-Path $env:LOCALAPPDATA "protocol-runners\$Version"
$ficheros = @('preparar-wsl-runners.ps1', 'alta-runners.sh', 'mantenimiento-runners.sh')

Write-Host "== protocol-runners $Version"
Write-Host "   origen: $Origen"
New-Item -ItemType Directory -Force -Path $Destino | Out-Null
foreach ($f in @('SHA256SUMS') + $ficheros) {
  Invoke-WebRequest -UseBasicParsing -Uri "$Origen/$f" -OutFile (Join-Path $Destino $f)
}
$sumas = @{}
foreach ($l in Get-Content (Join-Path $Destino 'SHA256SUMS')) {
  if ($l -match '^([0-9a-f]{64})\s+\*?(\S+)\s*$') { $sumas[$Matches[2]] = $Matches[1] }
}
foreach ($f in $ficheros) {
  $real = (Get-FileHash -Algorithm SHA256 -Path (Join-Path $Destino $f)).Hash.ToLowerInvariant()
  if ($sumas[$f] -ne $real) {
    Remove-Item -Recurse -Force $Destino
    throw "la suma SHA-256 de $f no coincide: no se ejecuta nada"
  }
}
Write-Host "   sumas SHA-256 verificadas; ficheros en $Destino"

# Se ejecuta en un proceso hijo con -ExecutionPolicy Bypass (solo para ese proceso, no cambia la configuracion):
# Windows no deja ejecutar .ps1 descargados con la politica por defecto, y asi los errores no cierran esta ventana.
$argumentos = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Destino 'preparar-wsl-runners.ps1'))
foreach ($k in $PSBoundParameters.Keys) {
  $v = $PSBoundParameters[$k]
  if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $argumentos += "-$k" } }
  else { $argumentos += "-$k"; $argumentos += "$v" }
}
$exe = (Get-Process -Id $PID).Path
& $exe @argumentos
if ($LASTEXITCODE -ne 0) { Write-Host "ERROR: preparar-wsl-runners.ps1 termino con codigo $LASTEXITCODE" -ForegroundColor Red }
