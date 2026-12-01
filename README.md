# protocol-runners

Alta y mantenimiento de runners self-hosted de GitHub Actions con un solo comando, en maquinas vacias:

- **Linux** (Ubuntu x86_64): runners en contenedores Docker.
- **Windows**: runners Linux dentro de una distro de WSL2.

Cada runner nace solo con su etiqueta unica (por ejemplo `protocol-linux-9`) y las extra que pidas. Nunca con la
etiqueta compartida de la CI (`protocol-linux` por defecto), salvo `--permitir-compartida` por decision del responsable:
un runner nuevo no debe recibir jobs antes de probarlo.

## Instalar

Primero siempre en seco (muestra el plan y no cambia nada); despues lo mismo sin `--seco` / `-Seco`. El token de
registro se pega cuando el script lo pide y no se ve en pantalla: GitHub, Settings -> Actions -> Runners -> New
self-hosted runner, bloque "Configure", valor de `--token` (caduca en una hora y vale para un solo uso).

### Linux (Ubuntu x86_64)

```bash
curl -fsSL https://raw.githubusercontent.com/jjballestas/protocol-runners/v1.0.0/instalar.sh | bash -s -- --repo https://github.com/OWNER/REPO --desde 9 --n 2 --etiqueta equipo2 --seco
curl -fsSL https://raw.githubusercontent.com/jjballestas/protocol-runners/v1.0.0/instalar.sh | sudo bash -s -- --repo https://github.com/OWNER/REPO --desde 9 --n 2 --etiqueta equipo2
```

Instala Docker, quita la suspension (tambien con la tapa cerrada), desactiva las actualizaciones automaticas, construye
la imagen (Ubuntu 24.04, PowerShell 7.4.6, runner 2.338.2, zona Europe/Madrid, usuario sin sudo), registra y arranca
los runners. Deja `alta.json` y la lista de paquetes en `/opt/runners`, y los comandos `alta-runners` y
`mantenimiento-runners`. Opciones: `alta-runners --help`.

### Windows (runners Linux en WSL2, sin administrador)

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/jjballestas/protocol-runners/v1.0.0/instalar.ps1))) -Distro UbuntuRunners -Repo https://github.com/OWNER/REPO -Desde 9 -N 2 -Etiqueta equipo2 -Seco
```

Crea la distro Ubuntu 24.04, activa systemd, evita que WSL se apague (`vmIdleTimeout=-1`), crea la tarea que la
mantiene viva al iniciar sesion, y en energia: enchufado no se suspende ni por inactividad ni al cerrar la tapa; con
bateria no se toca. Despues ejecuta el alta dentro de la distro. Avisa si falta el inicio de sesion automatico: sin el,
tras un reinicio los runners no vuelven hasta que alguien inicie sesion (se activa con Autologon de Microsoft
Sysinternals; la contrasena la escribe el usuario). Si Docker Desktop esta instalado, su integracion WSL debe estar
desactivada para esa distro.

## Mantenimiento (en la propia maquina)

```bash
mantenimiento-runners                                  # comprobar: solo lee
mantenimiento-runners --referencia dpkg-referencia.txt # y compara paquetes con otra maquina
sudo mantenimiento-runners --aplicar                   # actualiza; nunca con un job en curso (sale con codigo 3)
```

En Windows: `wsl -d UbuntuRunners -u root --exec bash /opt/runners-herramientas/mantenimiento-runners.sh`. Tambien
sirve para runners instalados como servicio systemd sin Docker. Codigos: 0 bien, 1 error, 2 avisos, 3 aplazado.
Rutina recomendada: todas las maquinas en la misma ventana, dos veces por semana, sin jobs; despues comparar las listas
`dpkg-*.txt` para confirmar que siguen iguales.

## Incorporar un runner a la CI

1. Decidir maquina, numero de runners (uno por nucleo fisico) y uso.
2. Alta en seco, revisar el plan, alta real. Nace solo con su etiqueta unica.
3. Comprobar en GitHub que esta Idle, con su etiqueta unica y sin la compartida.
4. Paridad de paquetes con un runner de produccion (`mantenimiento-runners --referencia ...`).
5. Sonda: un workflow de prueba dirigido a la etiqueta unica que reproduzca la preparacion real de la CI; verde en el
   runner nuevo y en uno de referencia, anotando los tiempos.
6. Escribir el criterio de vuelta atras (cuando se le quita la etiqueta) antes del paso 7.
7. Etiqueta compartida o de jobs concretos: solo por decision del responsable, con los datos de 4 a 6.
8. Revisar una a una las primeras corridas reales; un rojo por entorno = vuelta atras.
9. Entra en la rutina de mantenimiento.

## Seguridad

- Los comandos apuntan a una version fija (`v1.0.0`), nunca a `main`: un cambio en el repositorio no altera las
  instalaciones hasta que se publica y se usa una version nueva.
- Los lanzadores verifican la suma SHA-256 de cada script (`SHA256SUMS`) antes de ejecutar nada.
- Ningun secreto en el repositorio ni en las maquinas: el token se pide oculto, no va en la linea de comandos y se
  borra del disco al terminar el alta.

## Publicar una version nueva

1. Cambiar los scripts y probarlos en seco.
2. Cambiar `VERSION` en `instalar.sh` y `$Version` en `instalar.ps1`, y la version de los comandos de este README.
3. Regenerar `SHA256SUMS` (`sha256sum alta-runners.sh mantenimiento-runners.sh preparar-wsl-runners.ps1 instalar.sh instalar.ps1 > SHA256SUMS`).
4. Commit, etiqueta `vX.Y.Z` y push de la etiqueta.
