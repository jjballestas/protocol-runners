<#
preparar-wsl-runners.ps1 -- prepara un equipo Windows para runners Linux de GitHub Actions dentro de WSL2 y lanza
el alta (alta-runners.sh) dentro de la distro. Un solo comando, sin permisos de administrador.

Uso (PowerShell, como el usuario que tendra la sesion abierta):
  .\preparar-wsl-runners.ps1 -Distro UbuntuRunners -Repo https://github.com/OWNER/REPO -Desde 9 -N 2 -Etiqueta equipo2 -Seco
  .\preparar-wsl-runners.ps1 -Distro UbuntuRunners -Repo https://github.com/OWNER/REPO -Desde 9 -N 2 -Etiqueta equipo2

Que hace, en orden:
  1. Comprueba WSL2 y crea la distro (Ubuntu 24.04) si no existe, con el nombre y la carpeta indicados.
  2. Activa systemd en la distro (/etc/wsl.conf) y la reinicia si hacia falta.
  3. Pone vmIdleTimeout=-1 en %USERPROFILE%\.wslconfig (si no, WSL apaga la VM y mata los runners a mitad de job).
     Es global: se aplica al reiniciar WSL; el script NO hace "wsl --shutdown" porque pararia las otras distros.
  4. Crea la tarea programada WSL-<Distro>-keepalive (al iniciar sesion, sin limite, tambien con bateria) y la arranca.
  5. Enchufado: sin suspension por inactividad y sin suspension al cerrar la tapa; con bateria no cambia nada
     (salvo -SinEnergia, que no toca la energia). Comprueba el inicio de sesion automatico y avisa si falta.
  6. Copia alta-runners.sh y mantenimiento-runners.sh a /opt/runners-herramientas dentro de la distro.
  7. Ejecuta el alta dentro de la distro (pide el token oculto si hay runners sin registrar).

Limites conocidos:
  - Los runners viven mientras el usuario tenga la sesion iniciada (la tarea arranca al iniciar sesion). Para que
    vuelvan solos tras un reinicio hace falta el inicio de sesion automatico (Autologon de Sysinternals; la contrasena
    la escribe el usuario, nunca este script).
  - Si Docker Desktop esta instalado, su integracion WSL debe estar DESACTIVADA para esta distro (el alta lo comprueba).
  - Con -Seco no se cambia nada: solo se muestra el plan (y, si la distro ya existe con systemd, el plan del alta).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9._-]+$')] [string] $Distro,
  [Parameter(Mandatory)] [ValidatePattern('^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')] [string] $Repo,
  [Parameter(Mandatory)] [ValidateRange(1, 999)] [int] $Desde,
  [ValidateRange(1, 99)] [int] $N = 1,
  [string] $Etiqueta = '',
  [string] $Ubicacion = (Join-Path $HOME "WSL\$Distro"),
  [string] $Imagen = 'Ubuntu-24.04',
  [switch] $SinEnergia,
  [switch] $SoloPreparar,
  [switch] $Seco
)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
function Info($m) { Write-Host "== $m" }
function Plan($m) { Write-Host "   [seco] $m" }
function Falla($m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }
function Invoke-Wsl([string[]] $a) { & wsl.exe @a; if ($LASTEXITCODE -ne 0) { Falla "wsl $($a -join ' ') -> codigo $LASTEXITCODE" } }
function Invoke-Root([string] $cmd) { & wsl.exe -d $Distro -u root --exec bash -c $cmd; return $LASTEXITCODE }

$aqui = $PSScriptRoot
foreach ($f in 'alta-runners.sh', 'mantenimiento-runners.sh') {
  if (-not (Test-Path (Join-Path $aqui $f))) { Falla "falta $f junto a este script ($aqui)" }
}
$argsAlta = @('--repo', $Repo, '--desde', "$Desde", '--n', "$N")
if ($Etiqueta) { $argsAlta += @('--etiqueta', $Etiqueta) }

# ------------------------------------------------------------------ 1. WSL y distro
Info "1/7 WSL2 y distro '$Distro'"
& wsl.exe --version *> $null
if ($LASTEXITCODE -ne 0) { Falla "WSL no esta instalado o es antiguo. Instala WSL (wsl --install, como administrador) y repite." }
$distros = (& wsl.exe -l -q) | ForEach-Object { $_.Trim() } | Where-Object { $_ }
$existe = $distros -contains $Distro
if ($existe) {
  Write-Host "   la distro ya existe"
} elseif ($Seco) {
  Plan "crearia la distro: wsl --install $Imagen --name $Distro --location $Ubicacion --no-launch --web-download"
} else {
  New-Item -ItemType Directory -Force -Path (Split-Path $Ubicacion) | Out-Null
  Invoke-Wsl @('--install', $Imagen, '--name', $Distro, '--location', $Ubicacion, '--no-launch', '--web-download')
  $distros = (& wsl.exe -l -q) | ForEach-Object { $_.Trim() } | Where-Object { $_ }
  if ($distros -notcontains $Distro) { Falla "la distro '$Distro' no aparece tras instalarla" }
  $existe = $true
}

# ------------------------------------------------------------------ 2. systemd
Info "2/7 systemd en la distro"
if ($existe) {
  $pid1 = (& wsl.exe -d $Distro -u root --exec cat /proc/1/comm) | Select-Object -First 1
  if ("$pid1".Trim() -eq 'systemd') {
    Write-Host "   ya activo"
  } elseif ($Seco) {
    Plan "anadiria [boot] systemd=true a /etc/wsl.conf y haria wsl --terminate $Distro"
  } else {
    $rc = Invoke-Root "grep -q '^systemd=true' /etc/wsl.conf 2>/dev/null || printf '\n[boot]\nsystemd=true\n' >> /etc/wsl.conf"
    if ($rc -ne 0) { Falla "no se pudo escribir /etc/wsl.conf" }
    Invoke-Wsl @('--terminate', $Distro)
    $pid1 = (& wsl.exe -d $Distro -u root --exec cat /proc/1/comm) | Select-Object -First 1
    if ("$pid1".Trim() -ne 'systemd') { Falla "systemd no arranco en '$Distro' (PID 1 = $pid1)" }
    Write-Host "   activado"
  }
} else { Plan "activaria systemd tras crear la distro" }

# ------------------------------------------------------------------ 3. .wslconfig
Info "3/7 vmIdleTimeout=-1 en .wslconfig"
$cfg = Join-Path $HOME '.wslconfig'
$texto = if (Test-Path $cfg) { Get-Content $cfg -Raw } else { '' }
if ($texto -match '(?m)^\s*vmIdleTimeout\s*=\s*-1\s*$') {
  Write-Host "   ya puesto"
} elseif ($texto -match '(?m)^\s*vmIdleTimeout\s*=') {
  Falla ".wslconfig ya tiene otro vmIdleTimeout; ponlo a -1 a mano (los runners necesitan que la VM no se apague)"
} elseif ($Seco) {
  Plan "anadiria vmIdleTimeout=-1 en la seccion [wsl2] de $cfg (efecto al reiniciar WSL o el equipo)"
} else {
  $linea = "# Runners de GitHub Actions en WSL: sin apagado por inactividad (preparar-wsl-runners.ps1)`r`nvmIdleTimeout=-1"
  if ($texto -match '(?m)^\[wsl2\]\s*$') { $texto = $texto -replace '(?m)^\[wsl2\]\s*$', "[wsl2]`r`n$linea" }
  else { $texto = ($texto.TrimEnd() + "`r`n[wsl2]`r`n$linea`r`n").TrimStart() }
  [IO.File]::WriteAllText($cfg, $texto, [Text.Encoding]::ASCII)
  Write-Host "   anadido; se aplica al reiniciar WSL (reinicio del equipo o 'wsl --shutdown' sin jobs en curso)"
}

# ------------------------------------------------------------------ 4. keep-alive
$tarea = "WSL-$Distro-keepalive"
Info "4/7 Tarea programada $tarea"
$t = Get-ScheduledTask -TaskName $tarea -ErrorAction SilentlyContinue
if ($t) {
  Write-Host "   ya existe ($($t.State))"
} elseif ($Seco) {
  Plan "crearia la tarea: al iniciar sesion, conhost --headless wsl -d $Distro --exec /bin/sleep infinity, sin limite, con bateria"
} else {
  $accion = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless wsl.exe -d $Distro --exec /bin/sleep infinity"
  $disparo = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
  $ajustes = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
  Register-ScheduledTask -TaskName $tarea -Action $accion -Trigger $disparo -Settings $ajustes `
    -Description 'Mantiene viva la distro WSL de los runners (preparar-wsl-runners.ps1)' | Out-Null
  Write-Host "   creada"
}
if (-not $Seco) {
  if ((Get-ScheduledTask -TaskName $tarea).State -ne 'Running') { Start-ScheduledTask -TaskName $tarea }
  Write-Host "   en marcha"
}

# ------------------------------------------------------------------ 5. energia
Info "5/7 Energia (enchufado: nunca se suspende, tampoco con la tapa cerrada) e inicio de sesion"
# Enchufado: sin suspension ni hibernacion por inactividad y "no hacer nada" al cerrar la tapa (LIDACTION 0).
# Con bateria NO se toca: el portatil se suspende como siempre (tapa o inactividad) y, al despertar o al volver a
# iniciar sesion, la distro y los runners siguen (un job que estuviera en curso falla y GitHub lo reasigna o lo marca).
if ($SinEnergia) { Write-Host "   sin cambios (-SinEnergia)" }
elseif ($Seco) {
  $tapa = (& powercfg.exe /q SCHEME_CURRENT SUB_BUTTONS LIDACTION) -join "`n"
  $ac = if ($tapa -match '(?m)(?:corriente alterna|AC Power Setting Index)[^:]*:\s*0x0*([0-9a-f]+)') { $Matches[1] } else { '?' }
  Plan "powercfg: standby-timeout-ac 0, hibernate-timeout-ac 0 y tapa enchufado = no hacer nada (ahora: $ac; 0 = nada, 1 = suspender)"
} else {
  & powercfg.exe /change standby-timeout-ac 0
  & powercfg.exe /change hibernate-timeout-ac 0
  & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0
  if ($LASTEXITCODE -ne 0) { Falla "powercfg no pudo cambiar la accion de la tapa (prueba desde una consola de administrador)" }
  & powercfg.exe /setactive SCHEME_CURRENT
  Write-Host "   enchufado: no se suspende ni con la tapa cerrada; con bateria sigue su plan de siempre"
}
$auto = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name AutoAdminLogon -ErrorAction SilentlyContinue).AutoAdminLogon
if ("$auto" -eq '1') {
  Write-Host "   inicio de sesion automatico: activo (los runners vuelven solos tras un reinicio)"
} else {
  Write-Host "   AVISO: inicio de sesion automatico NO activo. Tras un reinicio (Windows Update, corte de luz) los runners no"
  Write-Host "          vuelven hasta que alguien inicie sesion. Para activarlo: Autologon de Microsoft Sysinternals"
  Write-Host "          (https://learn.microsoft.com/sysinternals/downloads/autologon), escribiendo TU la contrasena en su ventana."
}

# ------------------------------------------------------------------ 6. scripts dentro de la distro
Info "6/7 Scripts en /opt/runners-herramientas"
if ($existe -and -not $Seco) {
  $origen = (& wsl.exe -d $Distro --exec wslpath -a ($aqui -replace '\\', '/')) | Select-Object -First 1
  $rc = Invoke-Root "install -d -m 755 /opt/runners-herramientas && install -m 755 '$origen/alta-runners.sh' '$origen/mantenimiento-runners.sh' /opt/runners-herramientas/ && sha256sum /opt/runners-herramientas/*.sh"
  if ($rc -ne 0) { Falla "no se pudieron copiar los scripts a la distro" }
} else { Plan "copiaria alta-runners.sh y mantenimiento-runners.sh" }

# ------------------------------------------------------------------ 7. alta
Info "7/7 Alta de los runners dentro de '$Distro'"
if ($SoloPreparar) { Write-Host "   omitida (-SoloPreparar). Para hacerla:"; Write-Host "   wsl -d $Distro -u root --exec bash /opt/runners-herramientas/alta-runners.sh $($argsAlta -join ' ')"; exit 0 }
if ($Seco) {
  if ($existe -and "$pid1".Trim() -eq 'systemd') {
    $origen = (& wsl.exe -d $Distro --exec wslpath -a ($aqui -replace '\\', '/')) | Select-Object -First 1
    & wsl.exe -d $Distro --exec bash "$origen/alta-runners.sh" @argsAlta --seco
    $rcSeco = $LASTEXITCODE
  } else { Plan "ejecutaria: alta-runners.sh $($argsAlta -join ' ')"; $rcSeco = 0 }
  Info "En seco: no se ha cambiado nada."
  exit $rcSeco
}
& wsl.exe -d $Distro -u root --exec bash /opt/runners-herramientas/alta-runners.sh @argsAlta
if ($LASTEXITCODE -ne 0) { Falla "el alta termino con codigo $LASTEXITCODE (mira el mensaje de arriba)" }
Info "Listo. Mantenimiento desde Windows: wsl -d $Distro -u root --exec bash /opt/runners-herramientas/mantenimiento-runners.sh"
