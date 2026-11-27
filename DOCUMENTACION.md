# Gestión y Distribución de Uniformes — Cinépolis

SaaS interno para la gestión de stock, entregas, transferencias y dotación de uniformes entre sucursales Cinépolis. Backend en Python (FastAPI) + Supabase (PostgreSQL + Auth), frontend servido como HTML estático/dinámico desde el propio backend.

## 1. Arquitectura

```
Navegador
   │
   ▼
IIS (puerto 80, http://10.1.43.206/)
   │  proxy inverso (ARR + URL Rewrite)
   ▼
uvicorn (127.0.0.1:8000) — servicio de Windows "GestionDistribucionUvicorn"
   │
   ▼
main.py (FastAPI) ──► database.py (SupabaseManager) ──► Supabase (Postgres + Auth)
```

- **Backend**: FastAPI (`main.py`), expone vistas HTML (`/`, `/login`, `/dashboard`, `/superadmin`) y una API REST bajo `/api/...`.
- **Base de datos**: Supabase (Postgres gestionado) — no hay base de datos local. Toda persistencia y autenticación vive en Supabase.
- **Autenticación**: Supabase Auth (`auth.users`), con datos de rol/sucursal en la tabla propia `sucursal_usuaria`.
- **Frontend**: 3 páginas HTML servidas directamente por FastAPI vía `FileResponse` (no usa motor de templates Jinja2):
  - `templates/login.html`
  - `templates/dashboard_local.html` (vista de sucursal)
  - `templates/superadmin.html` (vista administrador global)
- **Estáticos**: `/images` y `/static` montados como `StaticFiles`.

El reporte de conciliación de inventario es de solo lectura y muestra existencias, dotación actual y totales de movimientos registrados por sucursal, producto y talla. Sin saldo inicial validado no calcula diferencias históricas; los registros históricos pueden ser incompletos y no incluyen todos los traslados de dotación. Los totales son informativos, no deben sumarse para calcular un saldo. Advierte sobre registros de stock duplicados. La migración y ambas vistas se probaron en Testeo; no se desplegaron en producción.

Como preparación del saldo inicial, `migrations/2026_trazabilidad_dotacion_traslados.sql` registra en la misma transacción las cantidades de dotación de cada traslado nuevo, incluso una marca cuando no tiene prendas. Mantiene el detalle de producto y talla asociado al movimiento de origen y destino, y revalida la sucursal para entregas y salidas de dotación. No reconstruye traslados anteriores ni calcula diferencias. El usuario informó que ejecutó correctamente la prueba combinada de migración y `tests/test_trazabilidad_dotacion_traslados.sql` en Testeo con rollback y luego aplicó la migración allí. También informó que pasaron en dos sesiones las pruebas de entrega y de devolución de dotación concurrentes con un traslado; se verificó la limpieza de los datos ficticios. Esto no cubre todas las posibles salidas concurrentes.

El corte físico por producto y talla está en preparación en `migrations/2026_conteo_inicial_conciliacion.sql`: inicia un conteo, recibe cantidades de stock y dotación por colaborador, y exige aprobación administrativa. Una comparación de instantáneas al enviar y aprobar impide aceptar cambios posteriores al inicio; no corrige existencias ni calcula un saldo teórico. La toma y comparación adquieren bloqueos temporales de escrituras sobre inventario, colaboradores y dotación, por lo que deben probarse en una ventana sin actividad. El usuario informó que la prueba combinada de la migración final y `tests/test_conteo_inicial_conciliacion.sql` terminó correctamente en Testeo con rollback y que luego aplicó la migración allí. La API y las interfaces locales están implementadas bajo `SGI_CONTEOS_INICIALES_ENABLED`, desactivado por defecto; falta validar el recorrido completo y el seguimiento de movimientos posteriores. No se ha aplicado en producción.

El componente de conteos se probó en navegador con un panel mínimo y respuestas simuladas: inicio, validación de cantidades incompletas, envío, diferencias, aprobación, ocultación con el flag desactivado y cancelación ante un conteo desactualizado. Esta prueba no valida las plantillas completas, la autenticación ni la integración real con Testeo.

También se probó en Testeo el recorrido de inicio y envío desde la interfaz de sucursal y aprobación desde Superadmin, usando cuentas autenticadas y datos ficticios. Se verificaron las diferencias mostradas y que el stock y la dotación no cambiaron. La prueba usó una instancia local separada, ya detenida; los datos ficticios de esa prueba se limpiaron y se verificó su ausencia. En una segunda prueba se verificaron la cancelación en borrador y el rechazo con observación, también sin cambios de stock ni dotación. La instancia de esa prueba se detuvo y se verificó la limpieza de los datos ficticios.

Para el cálculo futuro se acordó permitir cambios sin movimiento identificable, pero marcar el saldo como no verificable. Esa detección todavía no está implementada.

También se acordó que un ajuste de inventario aprobado después del corte deja el saldo no verificable hasta aprobar un nuevo conteo físico. El ajuste corrige el sistema y no se asumirá como movimiento físico.
El usuario informó que la prueba combinada de la guardia y un ajuste terminó sin errores en Testeo con rollback: el corte anterior quedó sin verificar y el nuevo conteo aprobado estableció otro corte.

El reporte informativo actual agrupa movimientos sin separarlos por corte y no sirve por sí solo como libro de saldos. Los lotes se descuentan al enviar y se incorporan al recibir o devolver; una anulación solo descuenta los ítems efectivamente revertidos. Las fechas `now()` reflejan el inicio de la transacción, por lo que filtrarlas por la fecha del corte no garantiza clasificar correctamente una operación concurrente. El cálculo deberá conservar una frontera transaccional y comprobar la correspondencia con los cambios observados antes de declarar un saldo verificable.

Compartir una transacción o coincidir en el total neto no identifica por sí solo cada cambio: una misma transacción puede incluir varios movimientos y modificaciones sin movimiento. La clasificación futura deberá vincular cada efecto observado con evidencia específica y dejar como no verificable cualquier efecto ambiguo o sin correspondencia.

En preparación local, `migrations/2026_conciliacion_facturas.sql` envuelve el registro de facturas completas y vincula cada efecto observado individual con su factura, solo cuando hay una única variación correspondiente a la prenda. Calcula el stock teórico a partir del conteo físico y esas variaciones, y expresa la diferencia como stock del sistema menos stock teórico. Cualquier otro cambio posterior, incluido un ajuste, deja el saldo sin verificar. La clasificación solo reconoce el cuerpo y modo de seguridad esperados del registro original; si cambian, la factura se registra pero sus efectos quedan sin clasificar. El envoltorio usa `SECURITY DEFINER` y está restringido a `service_role` para escribir evidencia que ese rol no puede modificar directamente; el registro original se conserva como función separada y su uso directo no clasifica efectos. El usuario informó que la prueba combinada terminó sin errores en Testeo con rollback. Después, con ambas migraciones instaladas temporalmente, informó que una transacción de factura iniciada antes del corte esperó su aprobación, clasificó el ingreso y se revirtió. Se verificaron la reversión, el retiro de los fixtures operativos y la restauración del cuerpo y permisos de la función original; el producto ficticio previo volvió a quedar inactivo. Las migraciones no quedaron instaladas ni están conectadas a la interfaz; faltan otros casos concurrentes.

Una etapa adicional local, `migrations/2026_conciliacion_entregas.sql`, intenta vincular cada entrega con sus variaciones individuales de stock y dotación y calcular saldos por colaborador cuando no hay cambios sin clasificar. Su primera prueba SQL falló; el usuario informó que la siguiente terminó correctamente con rollback. Una consulta posterior confirmó la limpieza de los objetos y el producto temporal y la restauración de las funciones originales. No debe instalarse antes de completar las pruebas de concurrencia. La consulta común fue modificada después de esa prueba y no está integrada a la interfaz. Para traslados de colaboradores se acordó dejar el saldo sin verificar si la dotación física difiere de la registrada o no hay conteo confiable.

La primera prueba de entregas en Testeo no clasificó los efectos porque el cuerpo instalado usa la clave advisory `entrega:` en lugar de la clave `stock:` del código local. El usuario confirmó mediante consulta de solo lectura que ese cambio de clave es la única diferencia entre los cuerpos. El usuario informó que la nueva prueba, que verifica la versión y sustituye temporalmente la función dentro de la transacción revertida, terminó correctamente. No se ha aplicado el cambio de forma permanente ni se ha probado su concurrencia.

Se preparó localmente `migrations/2026_conciliacion_salidas.sql` para mermas y devoluciones, con una consulta común para efectos de facturas, entregas y salidas. El usuario informó que una prueba conjunta anterior terminó correctamente con rollback y confirmó la restauración y limpieza. Después se actualizó la huella de la guardia; falta repetir la prueba y probar concurrencia. Si una salida no puede vincularse inequívocamente al registro en su transacción, permanece sin clasificar.

Se preparó localmente `migrations/2026_conciliacion_traspasos.sql` para clasificar transferencias de stock y envíos, recepciones y rechazos de lotes. La primera prueba en Testeo falló por un tipo de identificador; después de corregirlo, el usuario informó que la prueba conjunta con rollback pasó y confirmó la restauración y limpieza. Falta probar concurrencia.

Se preparó localmente `migrations/2026_conciliacion_desvinculaciones.sql` para vincular, solo cuando no exista ambigüedad, los efectos de devolución o merma por desvinculación con sus salidas. La guardia se modificó nuevamente para detectar cambios de actividad y eliminaciones aunque las prendas físicas no estén registradas. Por ahora estos eventos dejan sin verificar los saldos de la sucursal. El usuario informó que la prueba conjunta con rollback pasó y confirmó la restauración y limpieza; falta probar concurrencia.

Se preparó localmente `migrations/2026_conciliacion_anulaciones.sql` para clasificar únicamente descuentos efectivamente aplicados y respaldados por la revisión de la anulación. Si no había stock suficiente y el ítem no se descontó, no se registra una variación para él. Una revisión cuya transacción no pueda comprobarse de forma inequívoca queda sin clasificar. El usuario informó que la prueba conjunta con rollback pasó y confirmó la restauración y limpieza; falta validar concurrencia.

Se preparó localmente `migrations/2026_conciliacion_facturas_anteriores.sql` para clasificar el flujo previo de ingreso de facturas, que aún está disponible cuando no se habilitan las facturas completas. Reutiliza la evidencia de facturas. El usuario informó que la prueba conjunta con rollback pasó y confirmó la restauración y limpieza; falta validar concurrencia.

Se preparó localmente `migrations/2026_conciliacion_traslados_colaborador.sql` para identificar traslados por corte cuando ambos conteos son confiables y la dotación física del colaborador coincide con el sistema antes de trasladarlo. Por seguridad solo intenta clasificar los últimos cortes aprobados, con el colaborador presente en la instantánea inicial de origen y ausente en la de destino, y exige evidencia inequívoca del movimiento y sus efectos. Si faltan esas condiciones, hay diferencias o el corte es anterior, permanece sin verificar. La guardia y consulta común se modificaron para vincular la evidencia a cada corte. El usuario informó que la prueba conjunta ampliada con rollback pasó, incluyendo diferencias fuera de subtransacciones, dotación cero y transferencia de stock previa. En dos sesiones, un traslado iniciado antes del corte esperó la aprobación, quedó sin clasificar y fue revertido. En el orden inverso, el corte esperó a que se revirtiera el traslado y se aprobó sin cambios. En ambos casos se confirmó la restauración y limpieza. Una entrega iniciada antes del corte esperó la aprobación: quedó sin clasificar con la función actual de Testeo y se clasificó con ambos efectos al aplicar temporalmente la clave local; se revirtió y se confirmó la restauración. Una devolución, una transferencia de stock, un envío de lote, una factura anterior y una anulación iniciados antes del corte esperaron la aprobación, se clasificaron y se revirtieron; se confirmó la restauración y limpieza. Faltan otros escenarios concurrentes.

La consulta de saldos posteriores se preparó en el panel de conteos aprobados, con autorización por sucursal y acceso de Superadmin. Requiere `migrations/2026_reporte_saldo_conciliacion.sql` y activar `SGI_CONTEOS_INICIALES_ENABLED` y `SGI_CONCILIACION_SALDOS_ENABLED` una vez instaladas y validadas las etapas de conciliación. Los flags se desactivan por defecto; la API y la interfaz se probaron con datos simulados. El usuario informó que la prueba conjunta de la migración terminó con rollback y confirmó la restauración y limpieza. En Testeo, con instalación temporal, se comprobó desde Superadmin la aprobación de un conteo ficticio, los saldos sin movimientos y el aviso no verificable tras cambios ficticios compensados. El usuario informó la retirada y confirmó con la consulta posterior la limpieza y restauración. No se validó todavía el recorrido real con cuenta de sucursal ni todos los escenarios. Los estados no verificables no muestran saldos calculados y los movimientos anteriores al conteo no se reconstruyen.

Como primera etapa local se preparó `migrations/2026_guardia_conciliacion.sql`: registra transaccionalmente variaciones observadas y una frontera al aprobar el conteo. Un conteo sin frontera queda sin cobertura; si hubo cambios posteriores, incluso movimientos legítimos, se informa que aún no están clasificados. Solo devuelve el conteo físico inicial cuando no hay cambios observados; no calcula movimientos ni está conectado a la interfaz. Crea registros adicionales en cada cambio de inventario o dotación y adquiere bloqueos al aprobar. El usuario informó que la prueba combinada de la migración y `tests/test_guardia_conciliacion.sql` terminó sin errores en Testeo con rollback. Posteriormente informó que pasaron dos pruebas entre sesiones: una transacción iniciada antes del corte que escribe stock y dotación después, y una escritura confirmada antes de la aprobación, que provocó el rechazo del conteo desactualizado. Se verificaron los resultados persistidos y se retiraron la guardia temporal y los fixtures operativos; quedó un producto ficticio inactivo porque el catálogo prohíbe el borrado físico. La guardia no está instalada. Su impacto y otros casos de concurrencia requieren validación.

En una prueba posterior de facturas se detectó que la versión anterior podía ignorar cambios posteriores al corte dentro de su propia transacción cuando esta figuraba visible en la instantánea. Se corrigió localmente para usar el identificador de cambio en esa transacción y la visibilidad de instantánea para las demás. El usuario informó que la prueba de regresión terminó sin errores en Testeo con rollback y que la versión corregida también pasó el caso concurrente de factura descrito abajo. Faltan otros escenarios antes de aplicar esta versión.

El panel de monitoreo operativo está restringido a Superadmin. Cuenta intentos RPC instrumentados durante las últimas 24 horas, comprueba el listado del bucket de CSV y permite declarar manualmente la fecha de creación de un respaldo cuya integridad se verificó. Advierte cuando esa fecha tiene 7 días o más; la declaración no comprueba el archivo ni su restauración. Los eventos contienen solo tipo de operación, resultado y fecha, y se guardan por proyecto en SQLite bajo `logs/`; los eventos de más de 30 días se eliminan al registrar uno nuevo. El historial es local a la instancia o volumen y puede perderse en entornos efímeros. Los intentos fallidos de registro se informan en el log del servidor; el indicador de registro incompleto solo refleja el proceso que atiende la consulta. El panel no alerta fuera de la aplicación ni detecta su caída, y el listado de Storage no verifica subida o descarga. El panel y el listado de Storage se comprobaron en Testeo; las alertas de fallos se probaron con datos simulados. No se desplegó en producción.

### Facturas completas (en desarrollo; no habilitar todavía)

La migración `migrations/2026_facturas_completas.sql` se probó en Testeo dentro de una transacción revertida y luego se aplicó allí de forma permanente. Se verificaron el bucket privado, el límite de tamaño, los tipos permitidos y los permisos de reservas y funciones; no había reservas ni políticas sobre objetos de Storage. Se subió y descargó un PNG ficticio directamente en el bucket de Testeo y se verificó su eliminación. Ambas vistas se probaron con respuestas simuladas. El backend se probó en un proceso local aislado conectado a Testeo con identidad simulada: se consultó el panel de reservas, se rechazó un RUT inválido y se bloqueó la ruta antigua al habilitar la función en ese proceso. El 24/11/2026 se probó el ingreso integral desde la API local con identidad simulada y factura/PDF ficticios: se verificaron RUT normalizado, fecha, folio, importes, detalle, auditoría, aumento único de stock, reintento idempotente, historial y descarga autenticada del adjunto con hash coincidente. La muestra textual posterior tenía importes sin completar y un RUT emisor inválido; el endpoint la rechazó con HTTP 422 antes de reservar el comprobante. Con autorización se reprodujo su formato usando valores sintéticos y un PDF de QA: dos ítems de $10.000 y $15.000, total $25.000 (neto $21.008 e IVA $3.992), folio 12345. Se volvió a comprobar el flujo completo y el aumento único de stock por producto. Después se adaptó el diseño del PDF ficticio a prendas del proyecto, con aviso de no validez tributaria, precios unitarios IVA incluido, folio 12346 y total $595.000 (neto $500.000 e IVA $95.000). El ingreso de ese PDF exacto en Testeo verificó tres líneas, auditoría, idempotencia, stock incrementado en 2/3/5 unidades, historial y descarga privada con hash coincidente; los productos de prueba quedaron inactivos. Fixtures permanentes en Testeo: facturas 13/folio 1728049429, 14/folio 12345 y 15/folio 12346. No se usaron documentos reales ni se tocó producción. `SGI_FACTURAS_COMPLETAS_ENABLED` sigue en `false` por defecto. Con ella activada, las nuevas facturas requieren fecha de emisión, RUT válido, precios unitarios, total impreso y comprobante privado PDF/JPG/PNG de hasta 10 MB. Los importes son pesos enteros con IVA incluido; la suma de prendas se guarda por separado del total impreso. El folio se controla por proveedor. Las facturas históricas mantienen sus campos nuevos vacíos. Falta revisar una factura real/de demo cuando esté disponible y autoricen su uso. La identificación por firma no garantiza que el archivo sea estructuralmente válido o seguro.

**Correcciones de facturas (implementadas y validadas en Testeo; no habilitar todavía):** la sucursal solicita cambios de proveedor/RUT, número de factura o comprobante y Superadmin los aprueba o rechaza. Superadmin también puede solicitar y resolver correcciones de facturas de su propia bodega. Se conserva el registro original, el motivo y la resolución, incluso si se rechaza; los comprobantes rechazados permanecen en el bucket privado. Aplica a facturas históricas, no cambia prendas, cantidades, precios, totales ni stock y bloquea solicitudes/aprobaciones con anulación pendiente o aprobada. Las combinaciones anteriores de proveedor y número siguen reservadas. La migración `migrations/2026_correcciones_facturas.sql` se probó con rollback y se aplicó en Testeo; se verificaron esquema, RLS, triggers, permisos y rechazos de datos inválidos. El 24/11/2026, procesos aislados y la interfaz local probaron solicitudes, listados, idempotencia, aprobación/rechazo, cambios de proveedor/RUT/folio y carga/descarga de PDF ficticio. Se aprobó un adjunto y se rechazó otro; ambos siguen privados y sus hashes se verificaron. El registro original no cambió, la vista vigente conservó únicamente los cambios aprobados y el stock permaneció igual. Fixtures ficticios permanentes: factura 12, correcciones 2–6; adjuntos de correcciones 4 y 6 permanecen privados (aprobado y rechazado). El producto 8 quedó inactivo. Los flags se habilitaron solo en los procesos aislados y siguen en `false` en el entorno persistente. No se ha habilitado ni desplegado en producción.

La integración usa `SGI_CORRECCIONES_FACTURAS_SCHEMA_READY=false` y `SGI_CORRECCIONES_FACTURAS_ENABLED=false` por defecto. No habilitar ninguno antes de aplicar y validar la migración. Tras existir correcciones, mantener `SGI_CORRECCIONES_FACTURAS_SCHEMA_READY=true` en todas las instancias para seguir mostrando datos vigentes y consultando el historial; `SGI_CORRECCIONES_FACTURAS_ENABLED=false` deshabilita solicitudes y resoluciones sin ocultar las correcciones anteriores. Las reservas de comprobantes interrumpidas se consultan y revisan como las de ingreso; no se eliminan automáticamente. Estos controles no sustituyen un respaldo del bucket privado.

**Notificaciones internas en desarrollo:** la implementación local cubre solicitudes y resoluciones de ajustes, anulaciones, correcciones y traspasos; lotes en tránsito y su resolución; entregas y stock bajo. La lectura se registra por cuenta, no por persona si se comparte una cuenta. Los avisos por sucursal solo son visibles en esa sucursal; Superadmin recibe además los avisos destinados a administradores. Nuevas cuentas ven los avisos previos de su sucursal como no leídos. Los eventos se guardan en la misma transacción que la operación: si falla la captura, la operación también falla. Stock bajo usa el umbral configurado y genera un aviso al entrar en estado bajo, incluso por cambio de umbral; no repite mientras siga bajo.

La migración `migrations/2026_notificaciones_internas.sql` pasó en Testeo una prueba transaccional con rollback y se aplicó allí de forma permanente. Se verificaron esquema, RLS, triggers y permisos: la captura estaba desactivada y no había avisos ni lecturas. PostgREST devolvió la lista vacía con `service_role`, rechazó la lectura inválida y denegó el acceso directo a la tabla; un proceso local aislado consultó configuración y lista con identidades simuladas de usuario y admin, sin escrituras. La prueba con rollback cubrió stock bajo, lectura y permisos, fallo atómico, entrega idempotente, solicitudes y resoluciones, y avisos de traspasos. Falta validar el flujo real desde la aplicación. La captura en base de datos y `SGI_NOTIFICACIONES_ENABLED` nacen desactivadas; el flag controla la bandeja, no la captura. Cada activación explícita de captura generaría avisos para el stock que ya esté bajo, sin reconstruir eventos anteriores. La inicialización bloquea temporalmente escrituras de inventario y puede competir con operaciones en curso; realizarla en una ventana sin actividad y revisar cualquier error antes de reintentar. La bandeja se actualiza al abrirse y cada minuto en la primera página, y permite actualización manual. No envía correos.

El panel de Superadmin lista reservas pendientes, que pueden ser operaciones aún en curso o subidas interrumpidas. No se eliminan archivos automáticamente. Para investigar una reserva, usar su referencia y consultar `factura_comprobante_intento`, `factura_ingreso` y `api_idempotency_request` en el proyecto correcto; confirmar si hubo una factura exitosa y respaldar el bucket privado `facturas-comprobantes` por separado con `python tools/backup_storage.py backup --bucket facturas-comprobantes` antes de intervenir. El respaldo y su restauración para este bucket todavía no se han probado.

Para descartar una reserva realmente abandonada, primero detener todas las instancias de la aplicación y otros procesos que puedan subir comprobantes, y esperar a que finalicen todas las solicitudes en curso. Solo después, en el editor SQL del proyecto correcto, ejecutar el siguiente bloque con la referencia concreta. Si no devuelve una fila, no eliminar nada e investigar. `DESCARTADO` impide reutilizar esa clave y conserva la reserva como evidencia. Verificar de nuevo que ninguna factura referencia el objeto y, únicamente entonces, eliminarlo manualmente desde Storage si existe. No borrar objetos ante resultados ambiguos ni intentar esta operación mientras haya procesos activos.

```sql
update public.factura_comprobante_intento i
set estado = 'DESCARTADO', fecha_descarte = now()
where i.clave = 'REEMPLAZAR-POR-UUID'::uuid
  and i.estado = 'RESERVADO'
  and not exists (select 1 from public.factura_ingreso f where f.comprobante_path = i.object_path)
  and not exists (select 1 from public.api_idempotency_request r where r.idempotency_key = i.clave)
returning i.clave, i.object_path, i.estado;
```

## 2. Librerías usadas (`requirements.txt`)

| Librería | Uso |
|---|---|
| `fastapi` | Framework web / API REST |
| `uvicorn` | Servidor ASGI que ejecuta la app en producción |
| `a2wsgi` | Adaptador ASGI→WSGI (quedó en el código de una integración anterior con IIS/FastCGI, ya no se usa en el despliegue actual) |
| `pydantic` | Validación de modelos de entrada/salida de la API |
| `python-dotenv` | Carga de variables desde `.env` |
| `supabase` (+ `postgrest`, `supabase-auth`, `supabase-functions`, `storage3`, `realtime`) | Cliente oficial de Supabase (DB, Auth, Storage) |
| `httpx` | Cliente HTTP (usado internamente por el SDK de Supabase) |
| `openpyxl` | Generación en memoria de reportes XLSX adjuntos a notificaciones de entrega |
| `pyjwt`, `cryptography` | Verificación de tokens JWT de Supabase Auth |

Instalación: entorno virtual `.venv` dentro del proyecto (`python -m venv .venv`), dependencias instaladas con `pip install -r requirements.txt`. Python 3.14.

## 3. Variables de entorno (`.env`)

Archivo `.env` en la raíz del proyecto (no versionar / no compartir):

| Variable | Descripción |
|---|---|
| `SUPABASE_URL` | URL del proyecto Supabase |
| `SUPABASE_KEY` | Clave anon (pública) de Supabase |
| `SUPABASE_SERVICE_ROLE_KEY` | Clave **service_role** — usada por `database.py` para operaciones con privilegios elevados. Nunca exponerla al frontend. |

`database.py` valida al iniciar que `SUPABASE_URL`, `SUPABASE_KEY` y `SUPABASE_SERVICE_ROLE_KEY` existan; si falta alguna, la app no arranca. Las llamadas a Supabase Auth usan `SUPABASE_KEY`; `SUPABASE_SERVICE_ROLE_KEY` queda reservada para las operaciones privilegiadas del backend.

### SMTP corporativo y cola de entregas (preparación local)

`correo.py` prepara mensajes de entrega y salida en texto y HTML y dispone de transporte SMTP con STARTTLS, validación TLS y autenticación. La configuración se consulta solo al usar el módulo: `SGI_SMTP_ENABLED` es `false` por defecto; al activarla con `true` se requieren `SGI_SMTP_HOST`, `SGI_SMTP_USER`, `SGI_SMTP_PASSWORD` y `SGI_SMTP_FROM`. `SGI_SMTP_PORT` es opcional y por defecto es 587. Configura los secretos únicamente en el entorno privado del servidor, nunca en Git ni por chat.

La migración `migrations/2026_cola_correos_entregas.sql` prepara una cola transaccional para entregas; la captura nace desactivada. La nueva migración `migrations/2026_cola_correos_salidas.sql` agrega otra cola transaccional para mermas por desgaste, extravíos, renuncias sin devolución y devoluciones a proveedor o a stock. Debe aplicarse después de las migraciones de trazabilidad de movimientos y cola de entregas. Captura movimiento, motivo y detalle del producto junto con la operación, y omite transferencias. Ambas usan `tools/procesar_correos_entregas.py`, que procesa las colas por turnos en lotes acotados y solo envía con SMTP habilitado y captura activa. Los fallos previos al envío se reintentan hasta cinco intentos; resultados inciertos o reclamos abandonados pasan a `REVISION` sin reenvío automático. La falta de dirección queda en `SIN_DESTINATARIO`; direcciones compartidas por sucursal y colaborador generan una sola notificación. El panel requiere `SGI_MONITOREAR_COLA_CORREO=true` y no muestra direcciones.

Para cada correo de entrega, `reportes.py` genera un XLSX individual en memoria con el folio de entrega, fecha, sucursal, colaborador y detalle de prendas; el procesador lo adjunta como `entrega-<id>.xlsx`. No se guarda una copia adicional en Storage. La integración se probó con mocks y no envía correos por sí sola.

La migración de cola de entregas y su migración de resolución se aplicaron en Testeo tras pruebas con rollback; se confirmó captura desactivada, cola vacía, triggers activos, auditoría y acceso restringido a usuarios normales. Se probaron las cinco acciones de la interfaz con registros ficticios y se eliminaron los datos de prueba. El Superadmin puede marcar un correo en revisión como enviado, descartarlo o solicitar un reintento; también puede corregir el destinatario ausente para esa notificación, sin modificar la ficha. Las resoluciones quedan auditadas y las versiones impiden repetir una acción desactualizada.

Antes de solicitar un reintento hay que detener **todos** los procesadores y comprobar que el mensaje no se envió: un proceso antiguo podría seguir activo aun cuando un reclamo haya expirado. Al corregir una dirección, se debe comprobar también que el otro destinatario no recibió ya el correo; las direcciones de correos enviados se borran y no siempre es posible detectar coincidencias automáticamente.

En este equipo se creó la tarea Windows `SGI_Testeo_CorreosEntregas`, deshabilitada, cada cinco minutos y con ejecución solo mientras el usuario tenga sesión iniciada. Rechaza cualquier proyecto distinto de Testeo y escribe registros rotativos en `logs/cola_correos_testeo.log`; no se ha ejecutado y no debe habilitarse todavía. El usuario informó que aplicó la migración de salidas en Testeo y que la prueba SQL con rollback terminó correctamente; la cola quedó vacía. La prueba requiere captura inicialmente desactivada y revierte sus cambios. `SGI_SMTP_ENABLED` sigue desactivado; no se ha verificado la conexión corporativa ni enviado correos reales.

La migración `migrations/2026_preferencias_correo.sql` agrega preferencias independientes para entregas y salidas, tanto para la sucursal como para cada colaborador. La ausencia de una preferencia equivale a habilitado; la cuenta de sucursal puede administrar los valores de sus colaboradores y el backend valida la sucursal y el estado del colaborador. Las preferencias solo afectan operaciones futuras: no alteran elementos ya encolados. La migración no activa captura ni SMTP. Requiere las migraciones de ambas colas. El usuario informó que aplicó la migración y ejecutó correctamente `tests/test_preferencias_correo.sql` en Testeo; la prueba usa rollback. Falta validar la interfaz y el flujo real. La prueba requiere el procesador detenido y ambas capturas inicialmente desactivadas.

## 4. Estructura de carpetas relevantes

```
main.py                # App FastAPI + todos los endpoints
database.py             # Cliente Supabase (SupabaseManager: login, roles)
schema.sql               # Referencia del esquema de Supabase (no ejecutable tal cual)
templates/                # Vistas HTML (login, dashboard sucursal, superadmin)
images/                    # Estáticos servidos en /images
logs/                        # Logs de la app en producción (uvicorn.log, uvicorn.err.log)
csv_generados/                 # Archivos CSV legados; los nuevos se guardan en Supabase Storage
.venv/                          # Entorno virtual Python (no versionar)
tools/nssm.exe                   # Wrapper usado para correr uvicorn como servicio de Windows
web.config                        # Configuración del proxy inverso IIS → uvicorn
```

## 5. Endpoints principales (`/api/...`)

Agrupados por dominio funcional:

- **Auth**: `POST /api/login`
- **Colaboradores**: alta/baja/edición individual y masiva, dotación consolidada por colaborador y por sucursal
- **Catálogo e inventario**: catálogo de productos, inventario completo/disponible por sucursal, stock consolidado global (superadmin)
- **Facturas de ingreso**: alta de factura con detalle, historial por sucursal, solicitud y resolución de anulaciones
- **Entregas**: entregas masivas a colaboradores, historial de entregas, reporte global (superadmin)
- **Salidas de stock**: merma, extravío, renuncia sin devolución, transferencia, devolución a proveedor
- **Transferencias**: de stock y de colaboradores entre sucursales (con flujo de solicitud/resolución), transferencias por lote
- **Sucursales**: listado, alta (superadmin)
- **Notificaciones** y **CSV de entregas** (generación, historial, descarga, eliminación con expiración)

En el historial de entregas de la sucursal se pueden seleccionar hasta 100 registros y descargar un PDF con un comprobante independiente por entrega. Incluye detalle, declaración de recepción y espacio para firma manuscrita. Es una alternativa física provisional mientras no se integre una API de un tercero: no es firma electrónica y la copia firmada debe conservarse fuera del sistema. El comprobante se genera con los datos actuales relacionados a la entrega, sin guardar una copia histórica del PDF.

En **Stock Consolidado**, Superadmin puede consultar y descargar un resumen CSV por sucursal. El stock disponible se valora al precio actual del catálogo, no al costo histórico. El monto conocido de facturas suma el total impreso con IVA de las no anuladas y puede incluir conceptos distintos de prendas: no indica pagos ni ganancias. Las facturas sin importe se cuentan por separado, por lo que la suma puede ser parcial; se advierte también sobre precios de catálogo en cero y registros de stock duplicados. El resumen abarca todas las sucursales y no depende de los filtros de la tabla inferior. Sus consultas se realizan por separado y pueden reflejar cambios durante la lectura; la descarga no guarda un historial en el sistema.

Roles: `admin` (superadmin, visión global) y `usuario` (acotado a su sucursal), definidos en `sucursal_usuaria.rol`.

## 6. Esquema de base de datos (Supabase / Postgres)

Ver `schema.sql` para el detalle completo (columnas, checks, FKs). Tablas principales:

- `sucursal_usuaria` — sucursales + usuario/rol asociado (vínculo con `auth.users`)
- `colaborador` — dotación de personal por sucursal
- `producto_catalogo` — catálogo de prendas/insumos (talla, categoría, tipo, precio)
- `inventario_stock` — stock disponible/merma por sucursal, producto y talla
- `factura_ingreso` + `detalle_factura` — ingresos de mercadería por proveedor
- `entrega_insumo` + `detalle_entrega` — entregas de uniformes a colaboradores (con firma digital)
- `colaborador_stock_dotacion` — qué tiene en uso cada colaborador
- `salida_stock` — mermas, extravíos, devoluciones a proveedor
- `transferencia_producto` / `transferencia_stock_solicitud` / `transferencia_lote(_detalle)` — movimiento de stock entre sucursales
- `transferencia_colaborador(_solicitud)` / `colaborador_movimiento` — traslado de colaboradores entre sucursales
- `anulacion_factura_solicitud` + `anulacion_factura_detalle_revision` — flujo de anulación de facturas
- `notificacion` — notificaciones internas por sucursal
- `csv_generados` — control de CSVs exportados (con expiración)

## 7. Despliegue en IIS (Windows Server — `PROYECTOSCHILE`)

### Decisión de arquitectura

Se intentó primero el enfoque clásico **wfastcgi** (FastCGI puro sobre IIS), pero el proceso Python moría de forma intermitente antes de ejecutar cualquier línea de código, con errores de bajo nivel (`ERROR_DIRECTORY`, `ERROR_FILE_NOT_FOUND`) que persistían incluso corriendo el App Pool como `LocalSystem`. Se descartó por ser un proyecto sin mantenimiento activo, frágil en combinaciones recientes de Windows/Python. Se optó por el patrón moderno **reverse proxy**: la app corre nativamente con `uvicorn` y IIS solo enruta el tráfico.

### Componentes instalados en el servidor

- **Windows Feature `Web-CGI`**: habilitado (quedó de la prueba con wfastcgi, no se usa actualmente pero no estorba).
- **URL Rewrite Module** (Microsoft, oficial): instalado.
- **Application Request Routing — ARR** (Microsoft, oficial): instalado, con `system.webServer/proxy enabled="true"` a nivel de servidor.
- **NSSM** (`tools/nssm.exe` dentro del proyecto): envoltorio usado para registrar `uvicorn` como servicio de Windows.

### Sitio IIS

- Nombre: **`Gestion y Distribucion`**
- Ruta física: `c:\inetpub\wwwroot\Gestion y Distribucion`
- Application Pool: `GestionDistribucionAppPool` (sin código administrado, ya que solo hace de proxy)
- Binding: `http://10.1.43.206:80` (IP fija del servidor; no se usó hostname porque el servidor está en `WORKGROUP`, sin DNS interno)
- `web.config`: una única regla de `URL Rewrite` que reenvía todo el tráfico a `http://127.0.0.1:8000/{R:1}`

### Servicio de la aplicación

- Nombre del servicio de Windows: **`GestionDistribucionUvicorn`**
- Comando: `.venv\Scripts\python.exe -m uvicorn main:app --host 127.0.0.1 --port 8000`
- Tipo de inicio: **Automático** (arranca solo al prender el servidor, sin necesidad de login)
- Reinicio automático ante caída (configurado vía NSSM)
- Logs: `logs\uvicorn.log` (salida estándar) y `logs\uvicorn.err.log` (errores), con rotación a 5 MB

### Persistencia ante reinicios del servidor

No requiere intervención manual: `W3SVC` (IIS) y `GestionDistribucionUvicorn` están ambos configurados como servicios de **inicio automático**. Si el servidor se apaga y se vuelve a prender, ambos arrancan solos y el sitio vuelve a responder en `http://10.1.43.206/` sin que nadie tenga que ejecutar nada.

### Cómo actualizar el código en producción

1. Reemplazar/editar los archivos en `c:\inetpub\wwwroot\Gestion y Distribucion`.
2. Si cambiaron las dependencias: `.venv\Scripts\python.exe -m pip install -r requirements.txt`.
3. Reiniciar el servicio para que tome los cambios:
   ```powershell
   Restart-Service GestionDistribucionUvicorn
   ```
   (IIS no necesita reiniciarse, solo actúa como proxy).

### Diagnóstico rápido

```powershell
Get-Service GestionDistribucionUvicorn, W3SVC
Get-Content "c:\inetpub\wwwroot\Gestion y Distribucion\logs\uvicorn.err.log" -Tail 50
curl.exe -s -o NUL -w "STATUS: %{http_code}`n" http://10.1.43.206/login
```

## 8. Registro del sitio en IIS — qué se hizo y qué falta revisar

Resumen de todo lo que se configuró a nivel de servidor para dejar este proyecto corriendo en IIS, y los puntos importantes a tener en cuenta (algunos no tienen que ver con la app en sí, sino con el servidor completo).

### 8.1 Qué se registró para este proyecto

| Componente | Detalle |
|---|---|
| Sitio IIS | `Gestion y Distribucion`, físico en `c:\inetpub\wwwroot\Gestion y Distribucion` |
| Application Pool | `GestionDistribucionAppPool` (sin código administrado — solo hace de proxy) |
| Binding | `http://10.1.43.206:80` — **sin HTTPS, sin certificado** |
| Servicio de Windows | `GestionDistribucionUvicorn` (arranque automático, se reinicia solo si falla) |
| Módulos IIS instalados | URL Rewrite + Application Request Routing (ARR), oficiales de Microsoft, habilitados para hacer de proxy inverso hacia `uvicorn` |
| Certificado SSL propio | **No existe.** El tráfico (incluidas las contraseñas que se escriben en el login y en "Editar Perfil Sede") viaja sin cifrar por la red interna. |

### 8.2 ⚠️ Lo más urgente — no es de este proyecto, es del servidor completo

El sistema operativo **Windows Server 2019** de esta máquina (`PROYECTOSCHILE`) está activado con una **licencia de evaluación por tiempo limitado** (`ServerStandardEval`, canal `TIMEBASED_EVAL`), no con una licencia definitiva:

```
Estado de la licencia: con licencia
Expiración de la activación con límite de tiempo: 171 día(s)
```

Esto afecta a **los 4 sitios que corren en este servidor** (el nuestro, `CRM_QA-V2.1`, `InventarioTI` y el Default Web Site), no solo a "Gestión y Distribución". Cuando venza, Windows puede empezar a apagarse solo periódicamente o bloquear funciones hasta reactivarlo. Hay que gestionar con TI corporativo una licencia real (Volume Licensing / Datacenter/Standard con clave propia) bastante antes de que se cumplan los 171 días, o el servidor completo (no solo esta app) queda en riesgo.

Verificar el estado actual en cualquier momento:
```powershell
cscript //nologo C:\Windows\System32\slmgr.vbs /dli
```

### 8.3 Sobre el certificado de 5 años que viste

Ese certificado (`CN=10.1.43.206`, válido 2026–2031) **no es de este proyecto**. Pertenece al sitio `CRM_QA-V2.1`, que corre en el mismo servidor con binding HTTPS en el puerto 443. Es un certificado **autofirmado** (no emitido por una entidad certificadora real), así que aunque exista, cualquier navegador lo va a marcar como "no seguro" / "no confiable" igual — autofirmarlo no resuelve el problema de confianza, solo cifra el tráfico.

### 8.4 HTTPS agregado (autofirmado)

Se agregó un certificado autofirmado propio para este proyecto, sin tocar el binding 443 que ya usa `CRM_QA-V2.1`:

| Detalle | Valor |
|---|---|
| Certificado | `CN=10.1.43.206`, autofirmado, en `Cert:\LocalMachine\My` |
| Thumbprint | `ACB5F2AE1BE7B2F0F5289903E056DFC510E1F8E3` |
| Vigencia | 31-07-2026 → 31-07-2031 (5 años) |
| Binding nuevo | `https://10.1.43.206:8443` |
| Binding original | `http://10.1.43.206` (puerto 80) — sigue funcionando igual que antes |

El sitio ahora responde en **ambos**: `http://10.1.43.206/` (sin cifrar, como hasta ahora) y `https://10.1.43.206:8443/` (cifrado). Al ser autofirmado, el navegador va a mostrar una advertencia de "certificado no confiable" la primera vez — es esperado, hay que aceptar/continuar manualmente. No requirió cambios en `web.config` ni en la app: IIS termina el TLS antes de reenviar a `uvicorn` igual que con HTTP.

Pendiente si se quiere resolver la advertencia del navegador: obtener un certificado real (CA corporativa interna, o pasar el binding a un hostname DNS real + certificado público) en vez del autofirmado.

## 9. Controles ISO 27001 aplicados

### 9.1 Autorización real en la API (A.9 - Control de acceso)

Antes de este cambio, cualquier endpoint de la API confiaba ciegamente en el `id_sucursal` que mandaba el navegador (guardado en `localStorage`), sin verificar nada en el servidor. Cualquiera que supiera la URL podía operar sobre cualquier sede sin haber iniciado sesión.

Se implementó:
- `POST /api/login` ahora devuelve un `access_token` real de Supabase Auth.
- Un mecanismo (`obtener_usuario_actual` en `main.py`) que valida ese token en **cada** llamada a la API y determina el rol/sucursal real del usuario desde el servidor, no desde lo que mande el navegador.
- Cada endpoint exige ese token (401 si falta o es inválido) y verifica que el usuario solo opere sobre su propia sucursal (403 si intenta acceder a otra), salvo el rol `admin` que puede operar sobre todas.
- El frontend (`dashboard_local.html`, `superadmin.html`) manda el token automáticamente en cada request vía un interceptor de `fetch`, sin tener que modificar cada llamada individual.

### 9.2 Política de contraseñas (A.9.4)

Toda contraseña nueva o modificada (creación de sede o cambio de clave) debe tener mínimo 8 caracteres, incluir al menos una letra, un número y un carácter especial. Validado tanto en el navegador (`passwordEsSegura()` en `superadmin.html`) como en el servidor (`validar_password_segura()` en `main.py`) — la validación del navegador es solo para feedback inmediato, la del servidor es la que realmente protege, ya que el navegador se puede saltar.

### 9.3 Bug crítico encontrado durante las pruebas: sesión de administrador contaminada

Al implementar el punto 9.1, empezó a fallar la creación/edición de cuentas de sedes con el error `"User not allowed"` (Supabase devolvía `code: not_admin, status: 403`). Diagnóstico: `database.py` reutilizaba el **mismo cliente de Supabase** (`self.client`, configurado con la clave `service_role` para operaciones de administrador) tanto para las operaciones de admin como para autenticar usuarios en el login normal. Al iniciar sesión un usuario cualquiera, `self.client.auth.sign_in_with_password(...)` reemplazaba la sesión interna del cliente compartido por la de ese usuario regular — así, cualquier operación de administrador posterior (crear/actualizar cuentas) se ejecutaba con privilegios de usuario normal en vez de `service_role`, y Supabase la rechazaba.

**Corrección**: `login_user()` y `verificar_token()` en `database.py` ahora hacen sus propias llamadas HTTP aisladas (vía `httpx`) directo a la API de Supabase Auth, sin tocar `self.client`. El cliente compartido queda dedicado exclusivamente a operaciones con `service_role`, sin que ninguna autenticación de usuario pueda contaminarlo. Verificado con pruebas automatizadas: creación de cuenta, actualización de contraseña, acceso a sede propia (200), acceso a sede ajena (403), sin token (401) — todo funcionando correctamente tras el fix.

### 9.4 Row Level Security (RLS) en Postgres — defensa adicional (A.9)

Script en `migrations/2026_rls_policies.sql`, para pegar en el SQL Editor de Supabase. Cada usuario solo ve datos de su propia sucursal; las tablas de transferencias (stock, colaborador, lote) son visibles tanto para la sede origen como destino; `admin` ve y administra todo. No cambia el comportamiento actual de la app (el backend usa `service_role`, que ignora RLS por diseño) — es una capa de defensa para cualquier conexión futura con una clave de menor privilegio.

### 9.5 Mensajes de error genéricos (A.14.2)

Los 39 endpoints que devolvían `detail=str(e)` (el error crudo de Python/Postgres/Supabase) ahora pasan por `manejar_error()`: al cliente le llega un mensaje genérico ("No se pudo procesar la solicitud." / "Error interno del servidor."), y el detalle técnico real se registra en `logs/seguridad.log` para que quede disponible para diagnóstico sin exponerlo a quien provocó el error.

### 9.6 Protección contra fuerza bruta en `/api/login` (A.9.4)

Máximo 5 intentos fallidos por correo en una ventana de 15 minutos; al superarlo, responde `429` con el tiempo de espera. El contador vive en memoria del proceso (se reinicia si el servicio se reinicia — suficiente dado que corre como un solo proceso) y se limpia automáticamente al iniciar sesión con éxito.

### 9.7 Registro de auditoría de seguridad (A.12.4)

Nuevo archivo `logs/seguridad.log`, separado de los logs normales de la app, con marca de tiempo UTC. Registra: login fallido, bloqueo por fuerza bruta, acceso sin token, token inválido/expirado, cuenta deshabilitada, acceso denegado por sucursal, acceso denegado por rol de administrador, e inconsistencias de datos (ver 9.8). No requiere tabla nueva en Supabase ni cambios de esquema.

### 9.8 `DELETE /api/superadmin/sucursales/{id}` ahora es más seguro ante fallos parciales

Antes borraba primero la fila de la tabla y después la cuenta de Auth — si el segundo paso fallaba (nos pasó de verdad durante las pruebas), la sede desaparecía y quedaba una cuenta huérfana sin ningún aviso. Ahora el orden es al revés (Auth primero): si falla, la sede queda intacta y se puede reintentar sin haber perdido nada. Si el paso de Auth tiene éxito pero falla el borrado de la fila (mucho menos probable), se lo indica explícitamente al admin en vez de fallar en silencio, y queda registrado en `logs/seguridad.log` como `INCONSISTENCIA_DATOS`.

### 9.9 Pendiente (no implementado aún)

- Recorrido real de generación, descarga y eliminación de CSV en Supabase Storage verificado con datos ficticios en el proyecto aislado Testeo (subida privada con BOM UTF-8, descarga autenticada con validación de sucursal, rechazo de URL pública y borrado coordinado en Storage y BD). La política de backups y recuperación está documentada en `PUNTOS_IMPORTANTES.md`; el simulacro de restauración sigue pendiente.
- Herramienta de respaldo cifrado de objetos de Supabase Storage implementada; cobertura automatizada con mocks. El 22 de noviembre de 2026 se creó y verificó un respaldo real con un CSV ficticio en Testeo (1/1 archivos) y se eliminó el objeto temporal. Falta completar una restauración de prueba en un proyecto Supabase aislado.
- Política de retención de datos personales de colaboradores.
- MFA para cuentas de administrador.



# COLABORADOR A CARGO 
# GIOVANNI DONOSO PRACTICANTE EN SISTEMAS 2026 GDNOSO7@GMAIL.COM, +56941770349