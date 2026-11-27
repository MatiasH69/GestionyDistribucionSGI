# Puntos importantes del proyecto

Guía de orientación para entender, ejecutar y mantener el proyecto sin tener que leer cada línea de código. No contiene claves, contraseñas ni datos de usuarios.

## 1. Qué hace

Es una aplicación web para administrar uniformes e insumos entre sucursales. Permite, entre otras cosas:

- Administrar colaboradores, productos e inventario.
- Registrar facturas de ingreso y entregas de prendas.
- Registrar mermas y otras salidas de stock.
- Solicitar y resolver transferencias de stock o colaboradores.
- Buscar registros por texto y tipo, revisar reportes, notificaciones e historial, y exportar entregas a CSV.

## 2. Cómo está construida

```text
Navegador
  ├─ HTML, CSS y JavaScript en templates/
  └─ solicitudes HTTP a /api/...
          ↓
FastAPI en main.py
          ↓
SupabaseManager en database.py
          ↓
Supabase Auth y PostgreSQL
```

- **Backend:** Python con FastAPI; las rutas, validaciones y reglas principales están en `main.py`.
- **Interfaz:** páginas HTML con JavaScript propio en `templates/`; no hay un proyecto frontend separado ni un proceso de compilación de JavaScript.
- **Datos y cuentas:** Supabase provee PostgreSQL y autenticación. La aplicación no usa una base local.
- **Servidor local:** Uvicorn ejecuta la aplicación.
- **Producción:** este repositorio documenta un despliegue antiguo con IIS. Para la demo se configuró Render; el despliegue activo y el auto-deploy deben comprobarse en el panel de Render.

## 3. Archivos que conviene ubicar

| Archivo/carpeta | Para qué sirve |
|---|---|
| `main.py` | Crea la aplicación FastAPI, sirve las páginas, define la API, autentica y autoriza solicitudes. |
| `database.py` | Carga `.env`, crea el cliente privilegiado de Supabase y contiene las llamadas aisladas a Supabase Auth. |
| `templates/login.html` | Inicio de sesión. |
| `templates/dashboard_local.html` | Interfaz para usuarios de sucursal. |
| `templates/superadmin.html` | Interfaz de administración global. |
| `images/` | Logos e imágenes servidos por la aplicación. |
| `requirements.txt` | Dependencias Python fijadas para instalar el entorno. |
| `render.yaml` | Configuración del servicio web de Render: rama, instalación, inicio y variables requeridas. |
| `.python-version` | Fija Python 3.13 en Render para usar la misma versión menor probada localmente. |
| `.env` | Configuración local y secretos; está ignorado por Git y no debe subirse. |
| `schema.sql` | Referencia del esquema; la documentación indica que no debe ejecutarse directamente. |
| `migrations/` | SQL para crear/modificar tablas y políticas. Hay que confirmar el proyecto destino antes de ejecutar cualquier script. |
| `web.config` | Regla de proxy para la instalación documentada en IIS; no configura Render. |
| `DOCUMENTACION.md` | Documentación más extensa, especialmente sobre IIS y el esquema. |

## 4. Inicio de sesión y permisos

1. La cuenta y la contraseña se validan en **Supabase Auth**.
2. Después de autenticar, la aplicación busca al usuario en `public.sucursal_usuaria` mediante su UUID de Auth.
3. La fila debe indicar su sucursal, estar habilitada y tener el rol apropiado. Sin esa fila, puede autenticarse en Supabase pero no entrar a la aplicación.
4. El navegador guarda el token de acceso y datos de sesión en `localStorage`; las llamadas protegidas envían el token al backend.
5. El backend valida el token y vuelve a comprobar el perfil y los permisos.

Roles:

- **`usuario`:** debe operar dentro de su sucursal.
- **`admin`:** acceso global y funciones de administración. Solo asignarlo a personas de confianza.

Crear un usuario en Supabase Auth **no crea automáticamente** su perfil en `sucursal_usuaria`. Para cada cuenta, el UUID de Auth debe coincidir con `sucursal_usuaria.id_usuario`. Las cuentas de prueba deben usar datos ficticios.

## 5. Supabase y secretos

El backend necesita estas variables de entorno:

- `SUPABASE_URL`: URL del proyecto Supabase.
- `SUPABASE_KEY`: clave pública/anon del mismo proyecto; se usa para los endpoints de Auth.
- `SUPABASE_SERVICE_ROLE_KEY`: clave privilegiada del mismo proyecto; se usa desde el backend para consultas y operaciones administrativas.

La `service_role` debe existir únicamente en el entorno privado del servidor (por ejemplo, variables de entorno de Render) y nunca en GitHub, HTML/JavaScript o mensajes compartidos. El archivo `.env` local está incluido en `.gitignore`.

**Importante sobre RLS:** las consultas del backend usan `service_role`, que omite las políticas RLS de Supabase. Por eso las comprobaciones de token, rol y sucursal implementadas en `main.py` son esenciales; RLS no reemplaza esas reglas para las solicitudes de esta aplicación.

## 6. Base de datos y migraciones

Las tablas centrales cubren sucursales/cuentas (`sucursal_usuaria`), colaboradores, catálogo, inventario, facturas, entregas, salidas, transferencias, anulaciones, notificaciones y registros de CSV.

- Se decidió usar el proyecto que se venía llamando Testeo como base oficial. Este cambio de destino no aplica migraciones, no activa funciones en desarrollo ni elimina los datos de prueba existentes.
- Antes de usar datos reales, revisar las cuentas y registros de prueba y acordar qué conservar; respaldar la base y Storage y comprobar la recuperación. No borrar datos sin revisión.
- Confirmar en el entorno de despliegue que la URL y las claves de Supabase apuntan al proyecto elegido y revisar el auto-deploy antes de subir cambios. Mantener las claves únicamente en el entorno privado.
- La base real está en Supabase, no en la carpeta del proyecto.
- `schema.sql` es una referencia, según la documentación del repositorio.
- `migrations/2026_schema_completo.sql` se describe como creación del esquema para un proyecto nuevo y menciona un proyecto Supabase distinto del seleccionado durante la configuración de esta demo.
- No ejecutes una migración en Supabase sin confirmar el proyecto correcto, revisar si ya se aplicó y comprobar que el script corresponde a la versión actual. No vuelvas a crear tablas a ciegas.
- Los perfiles y los productos/datos de prueba también deben existir en el proyecto elegido para que las pantallas tengan información.

Para la exposición se cargaron datos ficticios en las sucursales `Demo Centro` y `Demo Norte`: tres productos, dos colaboradores, dos facturas históricas sin comprobante, dos entregas y una transferencia de stock pendiente. Los registros están identificados como DEMO y participan en los totales de la base oficial; aprobar la transferencia cambia el stock de ambas sucursales. El reporte de conciliación disponible es informativo y no reconstruye saldos históricos. La captura de correos y notificaciones estaba desactivada durante la carga; no se encolaron correos para esas entregas.

## 7. Respaldo y recuperación de Supabase

Este procedimiento es una guía operativa; todavía no se ha realizado un simulacro de restauración.

### Antes de usar datos importantes

1. Confirma el plan del proyecto y la cobertura disponible en **Supabase Dashboard → Database → Backups**. Según la documentación vigente, los planes Pro, Team y Enterprise tienen respaldos diarios gestionados, con ventanas de retención que varían por plan. En Free, exporta la base regularmente con [Supabase CLI `db dump`](https://supabase.com/docs/reference/cli/supabase-db-dump) y guarda la copia fuera del computador.
2. Si el impacto de perder cambios desde el último respaldo diario es inaceptable, evalúa Point-in-Time Recovery (PITR), sus costos y su retención. Confirma en la documentación si habilitarlo sustituye el respaldo diario para tu plan.
3. Registra el proyecto (nombre y referencia), fecha/hora del respaldo, quién lo generó y dónde se almacenó. Nunca guardes copias, contraseñas, tokens ni claves `service_role` en Git, `csv_generados/`, ni en un enlace público.
4. Protege las copias con cifrado y acceso restringido. Conserva una copia independiente del proyecto de Supabase; una copia guardada solo en el mismo equipo o proyecto no basta ante pérdida de acceso.
5. Supabase advierte que los respaldos de la base **no incluyen los objetos almacenados mediante Storage**: conservar el inventario de metadatos no recupera los archivos borrados. Para los CSV de entregas, se cuenta con la herramienta `tools/backup_storage.py` para respaldar, verificar y restaurar objetos de forma independiente.

### Respaldo y restauración independiente de Storage

El script `tools/backup_storage.py` permite gestionar los objetos de Storage sin depender de los volcados de base de datos:

Al restaurar, se infiere el MIME según la extensión reconocida: CSV, PDF, JPEG y PNG recuperan su tipo correspondiente; para extensiones desconocidas se usa `application/octet-stream`.

- **Generar respaldo:**
  ```powershell
  python tools/backup_storage.py backup --bucket csv-entregas
  ```
  Solicita una contraseña (mínimo 12 caracteres) y la confirma. El archivo `.zip.enc` se guarda por defecto en `%USERPROFILE%\SGI_Backups\storage_csv`, fuera del repositorio. El contenido se cifra con AES-GCM y la clave se deriva con PBKDF2-HMAC-SHA256; el ZIP interno incluye el manifiesto y hashes SHA-256. El listado de Storage se pagina para incluir más de 100 objetos. Guarda la contraseña por separado: no es posible recuperar un respaldo sin ella.

- **Verificar integridad del respaldo:**
  ```powershell
  python tools/backup_storage.py verify --backup "%USERPROFILE%\SGI_Backups\storage_csv\backup_....zip.enc"
  ```
  Solicita la contraseña y valida el cifrado, la estructura, las rutas, los tamaños y los checksums. No se conecta a Supabase ni escribe archivos descifrados al disco.

- **Previsualizar restauración (modo predeterminado):**
  ```powershell
  python tools/backup_storage.py restore --backup "%USERPROFILE%\SGI_Backups\storage_csv\backup_....zip.enc"
  ```
  Requiere las credenciales locales de Supabase y no escribe objetos. El proyecto de destino debe coincidir con el de origen. Para restaurar realmente, agrega `--apply`; el script exige confirmar escribiendo el hostname del proyecto. Usa `--allow-different-project` solo si verificaste que el destino es un proyecto aislado y desechable. La restauración no sobrescribe objetos existentes por defecto; `--overwrite` habilita expresamente esa conducta. `--bucket` permite elegir otro bucket.

Las pruebas automatizadas usan mocks. El 22 de noviembre de 2026 se generó y verificó un respaldo real en Testeo con un CSV ficticio (1/1 archivos); después se eliminó el objeto temporal y la restauración simulada identificó un objeto sin escribir cambios. El 24 de noviembre de 2026 se verificó también la restauración real de un objeto ficticio desde un respaldo cifrado hacia otro bucket temporal privado dentro de Testeo; se compararon los bytes y se eliminaron ambos buckets. Esto valida el flujo de archivos, pero no una restauración de la base ni de un proyecto Supabase completo. La herramienta todavía requiere una prueba con un destino de proyecto independiente antes de depender de una recuperación completa.

### Simulacro seguro de restauración

1. Usa una **organización/proyecto Supabase separado y desechable**, nunca Render ni el proyecto que contiene los datos actuales. Verifica el nombre y la referencia del proyecto de destino antes de cargar una copia.
2. Restaura la copia en ese proyecto nuevo, siguiendo el flujo de respaldo/restauración de Supabase o restaurando el dump con las instrucciones de la versión actual de la CLI. No uses la opción de restaurar sobre el proyecto original para un simulacro: una restauración allí puede dejarlo inaccesible durante el proceso y reemplazar datos posteriores al punto elegido.
3. Configura una instancia local separada para usar temporalmente las credenciales del proyecto restaurado. No sobrescribas el `.env` habitual ni incluyas secretos en comandos, capturas, tickets o el repositorio.
4. Verifica tablas y relaciones esenciales, cantidad/consistencia de registros de prueba, funciones RPC y políticas RLS; después prueba inicio de sesión con una cuenta ficticia y operaciones de solo lectura. Haz operaciones de escritura únicamente con fixtures descartables del proyecto aislado.
5. Comprueba aparte la recuperación de archivos de Storage, si aplica. Anota fecha del respaldo, tiempo de recuperación, fallos encontrados y correcciones; limpia el proyecto de simulacro solo después de comprobar que es el destino desechable correcto.

Los respaldos diarios/PITR dependen del plan y configuración actuales; revisa siempre las [instrucciones oficiales de backups de Supabase](https://supabase.com/docs/guides/platform/backups) antes de una recuperación. Sigue pendiente restaurar una copia de la base en un proyecto separado; no se ha restaurado ninguna copia en producción ni en Render.

## 8. Ejecutar localmente

Desde PowerShell, en la raíz del proyecto:

```powershell
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe -m uvicorn main:app --reload --host 127.0.0.1 --port 8000
```

Deja esa terminal abierta y visita:

- Aplicación: `http://127.0.0.1:8000/`
- Documentación interactiva de la API: `http://127.0.0.1:8000/docs`

Detén el servidor con `Ctrl+C`. El `.env` debe estar en la raíz, junto a `main.py`, y contener valores válidos del mismo proyecto Supabase.

Los scripts `start-local.ps1` y `stop-local.ps1` no son el método anterior: intentan controlar un servicio Windows registrado con NSSM y nombrado `SGI_PT_Uvicorn`, con un mensaje que menciona el puerto 9000. La documentación de IIS describe otra configuración (servicio y puerto 8000). Para desarrollo normal, usa Uvicorn directamente y no asumas que esos servicios ya existen.

## 9. Pruebas automáticas

Ejecuta la suite local con:

```powershell
.\.venv\Scripts\python.exe -m unittest discover -v
```

La suite local cubre 71 pruebas de paginas/recursos, login, permisos por rol/sucursal y contratos HTTP de operaciones atomicas de inventario, transferencias, catálogo, auditoría de facturas, trazabilidad, búsqueda global e idempotencia. Usa mocks y no escribe en Supabase; no sustituye pruebas de integracion.

El catálogo cuenta con API y pantalla administrativa para alta, edición, baja lógica/reactivación y listado de productos activos e inactivos. La migración `migrations/2026_catalogo_productos.sql` está aplicada en Supabase aislado. Se verificaron la columna `activo`, la RPC de actualización y el rechazo de cambios a productos con historial; el usuario confirmó la prueba funcional desde la interfaz.

La auditoría de facturas está implementada en `migrations/2026_auditoria_facturas.sql`, `main.py` y `templates/superadmin.html`; la migración está aplicada y verificada en Supabase aislado. Se comprobaron tres instantáneas históricas, los eventos de creación/detalle/solicitud/resolución/reverso, el bloqueo de modificaciones y la consulta del endpoint Superadmin. La resolución es transaccional y usa la identidad autenticada.

Como fixture permanente autorizado para la prueba de integración quedó la factura ficticia folio `2125896175` (ID 4) con su anulación aprobada (solicitud ID 1). El stock volvió a su nivel inicial y los registros no deben borrarse: están protegidos por el diseño append-only.

La entrega masiva usa la función PostgreSQL transaccional definida en `migrations/2026_entrega_masiva_atomica.sql`. Se aplicó y probó en el proyecto Supabase aislado: una entrega de una unidad actualizó stock/dotación e historial; una entrega superior al stock fue rechazada sin cambios parciales. La migración no se aplicó al proyecto de Render. Este paso no vuelve atómicos los demás escritores de stock (facturas, mermas y transferencias).

El ingreso de facturas usa la función transaccional en `migrations/2026_factura_ingreso_atomica.sql`. Se aplicó y probó en la base aislada: una factura ficticia guardó encabezado/detalle y aumentó el stock; un correlativo repetido se rechazó sin cambios adicionales. La migración no se aplicó al proyecto de Render.

El endpoint de mermas/devoluciones usa la funcion transaccional de `migrations/2026_stock_out_atomico.sql`, aplicada y probada en la base aislada (no en Render). Se verificaron merma/extravio, devolucion conforme y renuncia sin devolucion desde la aplicacion local. Tambien se intento devolver 2 unidades cuando solo habia 1 asignada: la RPC rechazo la operacion y el stock (12), la dotacion (1) y el historial de salidas permanecieron iguales.

La desvinculacion de colaboradores con dotacion usa una baja logica: procesa inventario y dotacion en una RPC y marca `colaborador.activo = false`, conservando el historial de entregas. La migracion `migrations/2026_desvincular_colaborador_atomico.sql` esta aplicada y probada en la base Supabase aislada (no en Render). Se verificaron los caminos de merma y devolucion a stock, el aviso sin eleccion, el rechazo de nuevas asignaciones a colaboradores inactivos y el rollback completo al provocar un fallo durante el procesamiento de varios articulos. Los registros ficticios de la prueba se limpiaron.

Las solicitudes y resoluciones de transferencias de stock/colaboradores, junto con la creacion y resolucion de lotes, usan RPC transaccionales en `migrations/2026_transferencias_atomicas.sql`. La migracion esta aplicada y probada en Supabase aislado (no en Render). Se verificaron aprobacion/rechazo de stock, rollback por desbordamiento, cambio de sucursal e historial de movimiento de colaborador, lotes con varios destinos, recepcion, rechazo con reposicion al origen y rollback de recepcion por fallo intermedio. Los fixtures temporales se limpiaron. Los endpoints usan el ID del usuario autenticado, no el enviado en el cuerpo.

La trazabilidad adicional de movimientos está implementada en `migrations/2026_trazabilidad_movimientos.sql` y aplicada en Supabase aislado. Desde la vista local de usuario de sucursal se probó una entrega masiva con motivo, una devolución a stock, una merma de inventario y una desvinculación con reintegro de dotación. Se verificaron en Supabase el actor autenticado, la fecha, el motivo, el colaborador cuando aplica y el detalle del producto/cantidad. La vista «Stock Local y Mermas» ahora incluye el historial paginado de salidas, con actor, tipo, motivo, colaborador, producto, talla y cantidad; su API respeta el acceso por sucursal. Los eventos históricos sin actor muestran «No registrado».

Estas pruebas dejaron registros permanentes en el proyecto aislado: el colaborador ficticio de prueba quedó inactivo y el stock del producto de prueba terminó en 13 unidades talla M y 1 unidad UNICA. No borrar los eventos de prueba. Los cambios de código siguen locales y no están publicados en Render.

La búsqueda global está disponible en las vistas de sucursal y Superadmin. Permite buscar por tipo de registro, texto o identificador, con 20 resultados por página (máximo 100); la sucursal se deriva del usuario autenticado y los resultados de admin son globales. La interfaz se comprobó en la vista local y las pruebas regresivas verifican permisos, sanitización y paginación. Las búsquedas solo leen registros; no se escribieron datos de prueba. El código continúa local y no está publicado en Render.

La prevención de operaciones duplicadas está implementada para facturas, entregas, salidas de stock, desvinculaciones, anulaciones y transferencias. Las vistas adjuntan claves UUID y conservan la misma clave ante reintentos de red; la API valida la clave y calcula una huella determinista del usuario, operación y argumentos. La migración `migrations/2026_idempotencia_operaciones.sql` reclama la clave, ejecuta la RPC original y persiste la respuesta en la misma transacción; reutilizarla con otro usuario, operación o contenido devuelve HTTP 409. La migración está aplicada en Supabase aislado. Se confirmó la tabla y la función, se comprobó el rollback de un payload inválido y se verificaron la reproducción de la respuesta cacheada y el conflicto por hash distinto con una fila técnica temporal, eliminada al finalizar. También pasan las pruebas locales y el reintento de red en interfaz. No se modificaron inventario ni datos de negocio.

Las alertas de stock bajo permiten configurar un umbral por sucursal, producto y talla (por defecto 3 unidades), desde el inventario de la sucursal o desde el inventario consolidado de Superadmin. La API restringe las modificaciones al inventario de la sucursal autorizada, salvo Superadmin. La migración `migrations/2026_alertas_stock_configurables.sql` está aplicada en Supabase aislado; se verificó la columna y se probó guardar el valor actual (3) desde Superadmin, sin cambiar el umbral ni el stock. El tablero global muestra los umbrales y alerta según el límite configurado.

## 10. Publicar cambios en la página de Render

La configuración como código está en `render.yaml`. Define un servicio Python para `main`, instala `requirements.txt`, inicia `main:app` con Uvicorn en el puerto asignado por Render y usa `/` como comprobación de salud. `.python-version` mantiene el servicio en Python 3.13.

Para crear o sincronizar el servicio:

1. En Render, crea un Blueprint seleccionando el repositorio `MatiasH69/GestionyDistribucionPT-demo` y la rama `main`, o sincroniza el Blueprint existente con ese repositorio.
2. Al crear el servicio, proporciona `SUPABASE_URL`, `SUPABASE_KEY` y `SUPABASE_SERVICE_ROLE_KEY` como variables privadas. No pongas sus valores en `render.yaml` ni en Git.
3. Espera el deploy y comprueba la URL del servicio, el estado del health check y los logs. Si ya existe un servicio, confirma que sincronizar el Blueprint no cree un servicio duplicado.
4. Aplica por separado las migraciones SQL que falten en el proyecto Supabase correcto; Render no las ejecuta.

El flujo habitual es:

1. Editar el código y probarlo localmente.
2. Revisar `git status` y asegurarse de que `.env` no aparezca como archivo por subir.
3. Crear un commit con los cambios.
4. Hacer `git push` a la rama que Render está observando.
5. Esperar que el despliegue termine y comprobar la página y los logs de Render.

Un commit guarda cambios en el computador; el push los sube a GitHub. Render solo los publicará automáticamente si está conectado al repositorio/rama correctos y el auto-deploy está activo. Los cambios de esquema de Supabase son un proceso aparte: subir código no aplica migraciones.

Que el commit esté en GitHub no confirma que Render esté conectado a este repositorio ni que el despliegue haya terminado. Comprueba el servicio y sus logs en el panel de Render.

## 11. Limitaciones relevantes para una demo

- **Render gratuito:** el servicio puede dormirse tras un periodo sin visitas y tardar al despertar. Revisa las condiciones actuales del plan en Render.
- **CSV persistentes:** el backend genera, descarga, elimina y expira CSV mediante el bucket privado `csv-entregas` de Supabase Storage. La migración `migrations/2026_csv_storage_privado.sql` se ejecutó en el proyecto aislado Testeo y el recorrido real de subida, descarga y eliminación fue verificado con datos ficticios (probando además el rechazo a otra sucursal y la inexistencia de acceso anónimo por URL pública). Las descargas usan la API autenticada, que comprueba sucursal y expiración; no se exponen URLs públicas.
- **CSV legados:** los registros creados antes del cambio pueden apuntar a archivos locales y se conservan compatibles, pero no se migran automáticamente a Storage. Esos archivos pueden desaparecer al reiniciar o desplegar el servicio.
- **Respaldo de Storage:** los objetos no están incluidos en los respaldos de base de datos. `tools/backup_storage.py` crea respaldos cifrados, valida manifiestos y hashes SHA-256, y restaura con modo de simulación por defecto, controles de proyecto y sobrescritura optativa. Las pruebas locales usan mocks; se creó y verificó un respaldo real con un CSV ficticio en Testeo, pero el simulacro de restauración aislado sigue pendiente.
- **Supabase gratuito:** el proveedor puede pausar proyectos con poca actividad según las condiciones vigentes del plan. Comprueba el panel si la aplicación deja de conectar.
- Usa cuentas y datos ficticios para compartir la demo; evita información personal o productiva.
- El token se guarda en `localStorage`, accesible al JavaScript que se ejecute en el mismo sitio. Evita introducir scripts de terceros o HTML no confiable; para un sistema con datos sensibles, conviene una revisión de seguridad antes de producción.

## 12. Diagnóstico rápido

- **“Credenciales incorrectas de Supabase Auth”:** revisar correo/contraseña y que `SUPABASE_URL` y las dos claves de servidor pertenezcan al mismo proyecto.
- **“El usuario no tiene una sucursal o rol asignado”:** el UUID de Authentication debe estar vinculado a una fila de `sucursal_usuaria`.
- **Error 403 / acceso no permitido:** comprobar el rol, el estado habilitado y que la cuenta opere sobre la sucursal correcta.
- **Render no refleja un cambio:** verificar que el commit se haya subido a la rama conectada y revisar el estado/logs del último deploy.
- **CSV nuevo no se genera:** comprobar que el bucket privado `csv-entregas` exista en el proyecto configurado y que el backend use la clave de servidor correcta.
- **CSV legado no descarga después de un reinicio/deploy:** el archivo local puede haberse perdido aunque su registro siga en Supabase.
- **Falla al iniciar localmente:** revisar `.env`, instalación de `requirements.txt`, disponibilidad del puerto y logs de Uvicorn.
- **Errores de lectura HTTP/2 en Windows:** el cliente Supabase usa HTTP/1.1 en Windows tras reproducir errores de socket con lecturas concurrentes. El cliente compartido configurado usa un timeout de 120 segundos; otros sistemas conservan la configuración predeterminada del SDK.

## 13. Qué validar antes de compartir ampliamente

- Que Render despliegue el commit esperado y use secretos del proyecto Supabase correcto.
- Que cada cuenta tenga rol mínimo necesario y perfil/sucursal correcto.
- Que el esquema, productos y datos ficticios estén completos.
- Que los CSV nuevos se puedan descargar después de reinicios y que se haya probado el respaldo/recuperación de Storage.
- Que no haya información real de colaboradores en una demo pública.
- Que exista una estrategia de copias de seguridad y recuperación si los datos pasan a ser importantes.
