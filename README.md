# Camera Time Sync

Herramienta independiente para verificar y sincronizar cámaras Hikvision y Vivotek.

Revisa todas las cámaras cada cinco horas. Un desfase de `-1`, `0` o `+1`
segundos se considera correcto; solamente ajusta el reloj cuando el desfase
absoluto es mayor a un segundo.

El servicio se llama **`camera-time-sync.service`**.

## Funciones

- Soporta cámaras Hikvision mediante ISAPI.
- Soporta cámaras Vivotek mediante CGI.
- Acepta cualquier cantidad de cámaras en un inventario.
- Comprueba el reloj cada cinco horas.
- Solo corrige desfases absolutos mayores a un segundo.
- Genera checklist Markdown e historial CSV.
- Verifica nuevamente la cámara después de corregirla.
- No muestra contraseñas en logs o reportes.

El RTSP se conserva en el inventario como referencia, pero el reloj se consulta
y ajusta mediante la API HTTP de cada cámara.

## Requisitos

- Linux con Bash.
- `curl`, `date`, `sed`, `awk` y `flock`.
- Acceso HTTP desde el servidor hacia las cámaras.
- Usuario de cámara con permisos para consultar y modificar la hora.

## Configuración

Crear el inventario real a partir del ejemplo:

```bash
cp camera-time-sync.conf.example camera-time-sync.conf
chmod 600 camera-time-sync.conf
```

Formato:

```text
enabled|vendor|name|url|username|password|timezone|rtsp_url
```

Ejemplos:

```text
1|hikvision|Carril 8|http://10.0.0.21|admin|clave|America/Mexico_City|rtsp://admin:clave@10.0.0.21:554/Streaming/Channels/101
1|vivotek|Carril 9|http://10.0.0.22|root|clave|America/Mexico_City|rtsp://root:clave@10.0.0.22:554/live1s1.sdp
```

`camera-time-sync.conf` está excluido de Git porque contiene credenciales.

## Probar sin cambiar el reloj

```bash
cd /home/agholdings/Downloads/camera-time-sync
./camera-time-sync.sh --once --dry-run
```

## Sincronizar

```bash
cd /home/agholdings/Downloads/camera-time-sync
./camera-time-sync.sh --once
```

## Servicio systemd

Instalar y arrancar el servicio de usuario:

```bash
cd /home/agholdings/Downloads/camera-time-sync
./install-user-service.sh
```

Comandos operativos:

```bash
systemctl --user status camera-time-sync.service
systemctl --user restart camera-time-sync.service
systemctl --user stop camera-time-sync.service
journalctl --user -u camera-time-sync.service -f
```

Los reportes se guardan en `camera-time-reports/`. El último checklist está en
`camera-time-reports/latest.md` y el historial acumulado en
`camera-time-reports/history.csv`.

La unidad usa `Restart=on-failure`, por lo que systemd reinicia el proceso si
termina inesperadamente.

## Agregar cámaras

Añadir una línea por cámara en `camera-time-sync.conf`:

```text
1|hikvision|Nombre|http://IP|usuario|contraseña|America/Mexico_City|rtsp://...
1|vivotek|Nombre|http://IP|usuario|contraseña|America/Mexico_City|rtsp://...
```

## Seguridad

- Mantener `camera-time-sync.conf` con permisos `600`.
- Publicar solamente `camera-time-sync.conf.example`.
- Usar una cuenta de cámara dedicada cuando el firmware lo permita.
- El repositorio no incluye configuraciones reales, reportes ni logs.
