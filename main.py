import hashlib
import io
import json
import logging
import os
import re
import sqlite3
import time
import uuid
import httpx
from collections import defaultdict
from pathlib import Path
from typing import Annotated, Optional, List, Literal
from fastapi import FastAPI, Request, HTTPException, Header, Depends, Query
from fastapi.staticfiles import StaticFiles
from a2wsgi import ASGIMiddleware
from fastapi.responses import HTMLResponse, FileResponse, Response
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator
from postgrest.exceptions import APIError
from starlette.concurrency import run_in_threadpool
from database import SupabaseManager, RefreshError
from correo import DetallePrenda, _direccion
from facturas import MAX_COMPROBANTE_BASE64, normalizar_rut, validar_comprobante
from monitoreo import MonitoreoLocal
from reportes import ComprobanteEntrega, crear_comprobantes_entrega_pdf, resumir_stock_y_facturas
import csv
from datetime import datetime, timedelta, timezone, date  # <-- AGREGADO date

app = FastAPI(title="Cinépolis - SGI Backend")
db = SupabaseManager()
wsgi_app = ASGIMiddleware(app)

# Obtener de forma estricta el directorio raíz donde está main.py para las vistas
CURRENT_DIR = Path(__file__).resolve().parent
monitor_operativo = MonitoreoLocal(CURRENT_DIR / "logs", db._url)
CSV_STORAGE_BUCKET = "csv-entregas"
CSV_STORAGE_PREFIX = f"storage://{CSV_STORAGE_BUCKET}/"
FACTURA_STORAGE_BUCKET = "facturas-comprobantes"

# --- MONTAR ARCHIVOS ESTÁTICOS (IMÁGENES) ---
app.mount("/images", StaticFiles(directory=CURRENT_DIR / "images"), name="images")
app.mount("/static", StaticFiles(directory=CURRENT_DIR / "static"), name="static")

# --- MODELOS DE DATOS PYDANTIC ---
class LoginRequest(BaseModel):
    email: str
    password: str

class RefreshTokenRequest(BaseModel):
    refresh_token: str

class SucursalCreate(BaseModel):
    nombre_suc: str
    correo_usuario_suc: str
    password: str

class SucursalEstadoUpdate(BaseModel):
    estado: bool

class SucursalPerfilUpdate(BaseModel):
    id_usuario: Optional[str] = None
    nombre_suc: str
    correo_usuario_suc: str
    password: Optional[str] = None

class ColaboradorCreate(BaseModel):
    rut: str
    nombre: str
    apellido: str
    correo: str
    tipo_personal: str
    talla_superior: str
    talla_inferior: str
    talla_calzado: str
    genero: Optional[str] = "no_responde"  # <-- NUEVO CAMPO

class DetalleFacturaItem(BaseModel):
    id_producto: int = Field(gt=0)
    talla: str = Field(min_length=1)
    cantidad: int = Field(gt=0)

class FacturaCreateRequest(BaseModel):
    correlativo_factura: int = Field(gt=0)
    rut_proveedor: str = Field(min_length=1)
    nombre_proveedor: str = Field(min_length=1)
    id_sucursal: int
    items: List[DetalleFacturaItem] = Field(min_length=1)


class DetalleFacturaCompletaItem(BaseModel):
    id_producto: int = Field(strict=True, gt=0, le=2147483647)
    talla: str = Field(min_length=1, max_length=100)
    cantidad: int = Field(strict=True, gt=0, le=2147483647)
    precio_unitario: int = Field(strict=True, ge=0, le=9007199254740991)


class FacturaCompletaRequest(BaseModel):
    correlativo_factura: int = Field(strict=True, gt=0, le=2147483647)
    rut_proveedor: str = Field(min_length=1, max_length=20)
    nombre_proveedor: str = Field(min_length=1, max_length=200)
    id_sucursal: int = Field(strict=True, gt=0, le=2147483647)
    fecha_emision: date
    total_impreso: int = Field(strict=True, ge=0, le=9007199254740991)
    items: List[DetalleFacturaCompletaItem] = Field(min_length=1, max_length=1000)
    comprobante_base64: str = Field(min_length=1, max_length=MAX_COMPROBANTE_BASE64)


class CorreccionFacturaRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id_factura: int = Field(strict=True, gt=0, le=2147483647)
    version_correccion: int = Field(strict=True, ge=0)
    motivo: str = Field(min_length=1, max_length=1000)
    correlativo_factura: Optional[int] = Field(default=None, strict=True, gt=0, le=2147483647)
    rut_proveedor: Optional[str] = Field(default=None, min_length=1, max_length=20)
    nombre_proveedor: Optional[str] = Field(default=None, min_length=1, max_length=200)
    comprobante_base64: Optional[str] = Field(default=None, min_length=1, max_length=MAX_COMPROBANTE_BASE64)


class ResolverCorreccionFacturaRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    estado: Literal["APROBADA", "RECHAZADA"]
    observacion: str = Field(min_length=1, max_length=1000)


class EntregaCreateRequest(BaseModel):
    id_colaborador: int
    id_producto: int
    talla: str
    cantidad: int
    id_usuario_actual: str
    id_sucursal: int

class SolicitudAnulacionRequest(BaseModel):
    id_factura: int = Field(gt=0)
    motivo: str = Field(min_length=1)

class ResolucionAnulacionRequest(BaseModel):
    estado: Literal["APROBADA", "RECHAZADA"]
    observacion_resolucion: str = ""

class StockOutRequest(BaseModel):
    origen: Literal["inventario", "dotacion"]
    id_colaborador: Optional[int] = None
    tipo_salida: Literal[
        "Merma por desgaste",
        "Extravio",
        "Devolucion conforme a Stock",
        "Renuncia sin devolucion",
    ]
    id_producto: int = Field(gt=0)
    talla: str = Field(min_length=1)
    cantidad: int = Field(gt=0)

class UmbralStockBajoRequest(BaseModel):
    umbral_stock_bajo: int = Field(ge=0, le=1000000)

class SolicitudAjusteInventarioRequest(BaseModel):
    id_stock: int = Field(gt=0)
    cantidad_sistema: int = Field(ge=0)
    version_conteo: int = Field(ge=0)
    cantidad_contada: int = Field(ge=0, le=1000000)
    motivo: str = Field(min_length=1, max_length=500)

class ResolucionAjusteInventarioRequest(BaseModel):
    estado: Literal["APROBADA", "RECHAZADA"]
    observacion_resolucion: str = Field(default="", max_length=500)

class ProductoCatalogoRequest(BaseModel):
    nombre_item: str = Field(min_length=1)
    categoria: str = Field(min_length=1)
    tipo_prenda: Literal["Superior", "Inferior", "Calzado", "Accesorio"]
    talla: str = Field(min_length=1)
    precio_unitario: float = Field(ge=0)
    tiene_variacion_genero: bool = False

class ProductoCatalogoEstadoRequest(BaseModel):
    activo: bool

class SolicitudTransferenciaStock(BaseModel):
    id_sucursal_origen: int = Field(gt=0)
    id_sucursal_destino: int = Field(gt=0)
    id_producto: int = Field(gt=0)
    talla: str = Field(min_length=1)
    cantidad: int = Field(gt=0)
    motivo: str
    id_usuario_solicita: Optional[str] = None

class SolicitudTransferenciaColab(BaseModel):
    id_colaborador: int = Field(gt=0)
    id_sucursal_origen: int = Field(gt=0)
    id_sucursal_destino: int = Field(gt=0)
    motivo: str
    id_usuario_solicita: Optional[str] = None

class ResolucionTransferenciaRequest(BaseModel):
    estado: Literal["APROBADA", "RECHAZADA"]
    observacion_resolucion: str
    id_usuario_resuelve: Optional[str] = None

class EntregaMasivaItem(BaseModel):
    id_producto: int = Field(gt=0)
    talla: str = Field(min_length=1)
    cantidad: int = Field(gt=0)

class EntregaMasivaRequest(BaseModel):
    id_colaborador: int
    items: List[EntregaMasivaItem] = Field(min_length=1)
    id_sucursal: int
    motivo: Optional[str] = Field(default=None, max_length=500)

class TransferenciaProducto(BaseModel):
    id_producto: int
    cantidad: int
    id_sucursal_destino: int

# --- MODELOS PARA LOTES DE TRANSFERENCIA (DISTRIBUCIÓN SUPERADMIN) ---
class LoteItem(BaseModel):
    id_producto: int = Field(gt=0)
    talla: str = Field(min_length=1)
    cantidad: int = Field(gt=0)

class LoteTransferenciaCreate(BaseModel):
    id_sucursal_origen: int = Field(gt=0)
    ids_sucursales_destino: List[int]
    id_usuario_envia: Optional[str] = None
    motivo: Optional[str] = None
    items: List[LoteItem]

class ResolucionLoteRequest(BaseModel):
    estado: Literal["RECIBIDO", "RECHAZADO"]
    id_usuario_recibe: Optional[str] = None
    observacion_resolucion: Optional[str] = None

# --- MODELOS PARA CSVs ---
class CSVGeneradoRequest(BaseModel):
    id_entregas: List[int]
    id_sucursal: int
    id_usuario: str


class ComprobantesEntregaRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id_sucursal: int = Field(strict=True, gt=0, le=2147483647)
    id_entregas: List[Annotated[int, Field(strict=True, gt=0, le=2147483647)]] = Field(
        min_length=1, max_length=100
    )

    @field_validator("id_entregas")
    @classmethod
    def entregas_unicas(cls, entregas: List[int]) -> List[int]:
        if len(set(entregas)) != len(entregas):
            raise ValueError("No se pueden repetir entregas.")
        return entregas


class RespaldoVerificadoRequest(BaseModel):
    fecha_respaldo: datetime


class ResolucionCorreoRequest(BaseModel):
    version: int = Field(ge=0)
    accion: Literal["MARCAR_ENVIADO", "DESCARTAR", "REINTENTAR", "CORREGIR_DESTINATARIO"]
    destinatario: Optional[str] = Field(default=None, max_length=254)


class PreferenciasCorreoRequest(BaseModel):
    entregas: bool
    salidas: bool


class InicioConteoInicialRequest(BaseModel):
    id_producto: int = Field(strict=True, gt=0, le=2147483647)
    talla: str = Field(min_length=1, max_length=100)


class DotacionConteoInicialItem(BaseModel):
    id_colaborador: int = Field(strict=True, gt=0, le=2147483647)
    cantidad: int = Field(strict=True, ge=0, le=2147483647)


class EnvioConteoInicialRequest(BaseModel):
    stock: int = Field(strict=True, ge=0, le=2147483647)
    dotacion: List[DotacionConteoInicialItem]


class ResolucionConteoInicialRequest(BaseModel):
    estado: Literal["APROBADO", "RECHAZADO"]
    observacion: Optional[str] = Field(default=None, max_length=1000)


# --- SEGURIDAD: auditoría, errores genéricos y freno de fuerza bruta (ISO 27001 - A.12.4 / A.9.4) ---
LOG_SEGURIDAD_PATH = CURRENT_DIR / "logs" / "seguridad.log"

def registrar_evento_seguridad(tipo: str, detalle: str):
    """
    Registra eventos de seguridad (login fallido, acceso denegado, token
    inválido, error interno) en un log aparte de los logs normales de la app,
    para poder auditarlos sin mezclarlos con el ruido operativo.
    """
    try:
        with open(str(LOG_SEGURIDAD_PATH), "a", encoding="utf-8") as f:
            marca = datetime.now(timezone.utc).isoformat()
            f.write(f"{marca} | {tipo} | {detalle}\n")
    except Exception:
        pass  # el logging nunca debe romper el request


def manejar_error(e: Exception, status_code: int = 400):
    """
    ISO 27001 - A.14.2: no exponer detalles internos (nombres de tabla,
    stacktraces, mensajes crudos de la BD) al cliente. Registra el error
    real en el log de seguridad y devuelve un mensaje genérico.
    """
    registrar_evento_seguridad("ERROR_INTERNO", f"{type(e).__name__}: {e}")
    mensaje = "Error interno del servidor." if status_code >= 500 else "No se pudo procesar la solicitud."
    raise HTTPException(status_code=status_code, detail=mensaje)


# Freno de fuerza bruta en /api/login: intentos fallidos por correo, en memoria.
# Se reinicia si el servicio se reinicia — suficiente para un solo proceso (nuestro caso).
_intentos_login_fallidos = defaultdict(list)
MAX_INTENTOS_LOGIN = 5
VENTANA_BLOQUEO_SEGUNDOS = 15 * 60  # 15 minutos

def verificar_bloqueo_login(email: str):
    ahora = time.time()
    intentos = _intentos_login_fallidos[email]
    intentos[:] = [t for t in intentos if ahora - t < VENTANA_BLOQUEO_SEGUNDOS]
    if len(intentos) >= MAX_INTENTOS_LOGIN:
        registrar_evento_seguridad("LOGIN_BLOQUEADO", f"email={email} excedió {MAX_INTENTOS_LOGIN} intentos en {VENTANA_BLOQUEO_SEGUNDOS // 60} min")
        raise HTTPException(
            status_code=429,
            detail=f"Demasiados intentos fallidos. Intenta nuevamente en {VENTANA_BLOQUEO_SEGUNDOS // 60} minutos."
        )

def registrar_intento_fallido(email: str):
    _intentos_login_fallidos[email].append(time.time())

def limpiar_intentos_fallidos(email: str):
    _intentos_login_fallidos.pop(email, None)


# --- AUTENTICACIÓN Y AUTORIZACIÓN (ISO 27001 - A.9 Control de acceso) ---
def obtener_usuario_actual(authorization: Optional[str] = Header(None)) -> dict:
    """
    Valida el token Bearer enviado por el frontend contra Supabase Auth y
    retorna el perfil real (rol, sucursal) del usuario autenticado.
    Se usa como Depends() en cada endpoint protegido.
    """
    if not authorization or not authorization.startswith("Bearer "):
        registrar_evento_seguridad("ACCESO_SIN_TOKEN", "Solicitud a la API sin header Authorization")
        raise HTTPException(status_code=401, detail="No autenticado. Falta el token de acceso.")

    token = authorization.removeprefix("Bearer ").strip()
    perfil = db.verificar_token(token)

    if not perfil:
        registrar_evento_seguridad("TOKEN_INVALIDO", "Token inválido o expirado presentado a la API")
        raise HTTPException(status_code=401, detail="Sesión inválida o expirada. Inicia sesión nuevamente.")

    if not perfil.get("estado", True):
        registrar_evento_seguridad("ACCESO_CUENTA_DESHABILITADA", f"id_suc={perfil.get('id_suc')}")
        raise HTTPException(status_code=403, detail="El acceso para esta sucursal se encuentra deshabilitado.")

    return perfil


def verificar_acceso_sucursal(usuario: dict, id_sucursal: int):
    """Un usuario de sucursal solo puede operar sobre su propia sede. El admin puede sobre todas."""
    if usuario["rol"] != "admin" and usuario["id_suc"] != id_sucursal:
        registrar_evento_seguridad(
            "ACCESO_DENEGADO",
            f"usuario id_suc={usuario.get('id_suc')} intentó operar sobre id_sucursal={id_sucursal}"
        )
        raise HTTPException(status_code=403, detail="No tienes permiso para operar sobre esta sucursal.")


def requerir_admin(usuario: dict):
    """Para endpoints exclusivos de /api/superadmin/*."""
    if usuario["rol"] != "admin":
        registrar_evento_seguridad(
            "ACCESO_DENEGADO_ADMIN",
            f"usuario id_suc={usuario.get('id_suc')} intentó una acción exclusiva de administrador"
        )
        raise HTTPException(status_code=403, detail="Esta acción requiere rol de administrador.")


def requerir_clave_idempotencia(
    clave: Optional[str] = Header(None, alias="Idempotency-Key"),
) -> str:
    if not clave:
        raise HTTPException(status_code=428, detail="Falta la clave de idempotencia de la operación.")
    try:
        return str(uuid.UUID(clave))
    except ValueError as error:
        raise HTTPException(status_code=400, detail="La clave de idempotencia debe ser un UUID válido.") from error


def _rpc_operativa(nombre: str, parametros: dict, operacion: str):
    try:
        resultado = db.client.rpc(nombre, parametros).execute()
    except APIError as error:
        monitor_operativo.registrar_operacion(
            operacion, "rechazada" if error.code in ("P0001", "P0002") else "fallida"
        )
        raise
    except Exception:
        monitor_operativo.registrar_operacion(operacion, "fallida")
        raise
    datos = resultado.data
    if isinstance(datos, dict) and datos.get("_idempotency_conflict"):
        estado = "rechazada"
    elif isinstance(datos, dict) and datos.get("status") == "success":
        estado = "exitosa"
    else:
        estado = "fallida"
    monitor_operativo.registrar_operacion(operacion, estado)
    return resultado


def ejecutar_operacion_idempotente(
    clave: str,
    usuario: dict,
    operacion: str,
    argumentos: dict,
) -> dict:
    contenido = json.dumps(
        {"operacion": operacion, "argumentos": argumentos},
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    )
    huella = hashlib.sha256(contenido.encode("utf-8")).hexdigest()
    resultado = _rpc_operativa("ejecutar_operacion_idempotente", {
        "p_idempotency_key": clave,
        "p_id_usuario": usuario["id_usuario"],
        "p_operacion": operacion,
        "p_request_hash": huella,
        "p_argumentos": argumentos,
    }, operacion)
    if not isinstance(resultado.data, dict):
        raise RuntimeError("La función de idempotencia devolvió una respuesta inesperada.")
    if resultado.data.get("_idempotency_conflict"):
        raise HTTPException(
            status_code=409,
            detail=resultado.data.get("message") or "La clave de operación ya fue utilizada.",
        )
    return resultado.data


def _normalizar_termino_busqueda(termino: str) -> str:
    termino = " ".join(re.sub(r"[^\w\s.@/-]", " ", termino, flags=re.UNICODE).split())
    if len(termino) < 2:
        raise HTTPException(status_code=422, detail="Ingresa al menos 2 caracteres válidos para buscar.")
    return termino


def _consultar_busqueda_global(
    tabla: str,
    seleccion: str,
    campos_texto: List[str],
    campos_numericos: List[str],
    campo_id: str,
    campo_fecha: str,
    termino: str,
    id_sucursal: Optional[int],
    campos_sucursal: tuple,
    limite: int,
) -> List[dict]:
    filtros = [f"{campo}.ilike.%{termino}%" for campo in campos_texto]
    if termino.isdigit():
        filtros.extend(f"{campo}.eq.{termino}" for campo in campos_numericos)

    registros = {}
    columnas_sucursal = campos_sucursal if id_sucursal is not None else (None,)
    for campo_sucursal in columnas_sucursal:
        consulta = db.client.table(tabla).select(seleccion)
        if campo_sucursal:
            consulta = consulta.eq(campo_sucursal, id_sucursal)
        consulta = consulta.or_(",".join(filtros))\
            .order(campo_fecha, desc=True)\
            .range(0, limite - 1)
        for fila in consulta.execute().data:
            registros[fila[campo_id]] = fila
    return list(registros.values())


def validar_password_segura(password: str):
    """
    ISO 27001 - A.9.4 Política de contraseñas.
    Exige mínimo 8 caracteres, al menos una letra, un número y un carácter especial.
    Solo se aplica a contraseñas nuevas o que se estén cambiando (no retroactivo).
    """
    if len(password) < 8:
        raise HTTPException(status_code=400, detail="La contraseña debe tener al menos 8 caracteres.")
    if not re.search(r"[A-Za-z]", password):
        raise HTTPException(status_code=400, detail="La contraseña debe incluir al menos una letra.")
    if not re.search(r"[0-9]", password):
        raise HTTPException(status_code=400, detail="La contraseña debe incluir al menos un número.")
    if not re.search(r"[^A-Za-z0-9]", password):
        raise HTTPException(status_code=400, detail="La contraseña debe incluir al menos un carácter especial (ej. !@#$%&*).")


# --- RUTAS DE NAVEGACIÓN (VISTAS HTML DENTRO DE TEMPLATES) ---
@app.get("/", response_class=HTMLResponse)
@app.get("/login", response_class=HTMLResponse)
def vista_login():
    html_path = CURRENT_DIR / "templates" / "login.html"
    if not html_path.exists():
        raise HTTPException(status_code=404, detail=f"No se encontró login.html en: {html_path}")
    return FileResponse(str(html_path))

@app.get("/dashboard", response_class=HTMLResponse)
def vista_dashboard():
    html_path = CURRENT_DIR / "templates" / "dashboard_local.html"
    if not html_path.exists():
        raise HTTPException(status_code=404, detail=f"No se encontró dashboard_local.html en: {html_path}")
    return FileResponse(str(html_path))

@app.get("/superadmin", response_class=HTMLResponse)
def vista_superadmin():
    html_path = CURRENT_DIR / "templates" / "superadmin.html"
    if not html_path.exists():
        raise HTTPException(status_code=404, detail=f"No se encontró superadmin.html en: {html_path}")
    return FileResponse(str(html_path))


# --- ENDPOINTS DE AUTENTICACIÓN ---
@app.post("/api/login")
def login(data: LoginRequest):
    verificar_bloqueo_login(data.email)
    try:
        auth_res = db.login_user(data.email, data.password)

        if not auth_res or not auth_res.user:
            registrar_intento_fallido(data.email)
            registrar_evento_seguridad("LOGIN_FALLIDO", f"email={data.email}")
            raise HTTPException(status_code=401, detail="Credenciales incorrectas de Supabase Auth.")

        user_uid = auth_res.user.id
        res_perfil = db.client.table("sucursal_usuaria").select("*").eq("id_usuario", user_uid).execute()

        if not res_perfil.data or len(res_perfil.data) == 0:
            registrar_evento_seguridad("LOGIN_SIN_PERFIL", f"email={data.email} uid={user_uid}")
            raise HTTPException(status_code=403, detail="El usuario no tiene una sucursal o rol asignado en la base de datos.")

        perfil = res_perfil.data[0]

        if not perfil.get("estado", True):
            registrar_evento_seguridad("LOGIN_CUENTA_DESHABILITADA", f"email={data.email}")
            raise HTTPException(status_code=403, detail="El acceso para esta sucursal se encuentra deshabilitado.")

        limpiar_intentos_fallidos(data.email)

        return {
            "status": "success",
            "rol": perfil.get("rol"),
            "id_suc": perfil.get("id_suc"),
            "id_usuario": perfil.get("id_usuario"),
            "nombre_suc": perfil.get("nombre_suc"),
            "access_token": auth_res.session.access_token,
            "refresh_token": auth_res.session.refresh_token
        }
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 401)


@app.post("/api/logout")
def logout(authorization: str = Header(None), usuario_actual: dict = Depends(obtener_usuario_actual)):
    """
    Cierra la sesión del usuario en Supabase Auth invalidando el refresh token
    server-side. El access_token JWT emitido puede seguir siendo válido hasta
    su expiración natural; Supabase no garantiza revocación instantánea de JWTs.
    Devuelve HTTP 502 si Supabase no confirmó el cierre. El frontend debe limpiar
    la sesión local incluso en ese caso, pero informar que el refresh token podría
    seguir activo.
    """
    token = None
    if authorization and authorization.lower().startswith("bearer "):
        token = authorization[7:]

    exito = db.logout_supabase_session(token) if token else False

    if exito:
        return {
            "status": "success",
            "mensaje": (
                "Sesión cerrada. El token de acceso puede seguir siendo válido "
                "hasta su expiración natural."
            ),
        }
    registrar_evento_seguridad(
        "ERROR_LOGOUT_SUPABASE",
        f"No se pudo invalidar la sesión de id_usuario={usuario_actual.get('id_usuario')}",
    )
    raise HTTPException(
        status_code=502,
        detail=(
            "No se pudo cerrar la sesión en el servidor. "
            "La sesión local se cerrará, pero el refresh token podría seguir activo."
        ),
    )


@app.post("/api/refresh-token")
def refresh_token_endpoint(data: RefreshTokenRequest):
    """
    Renueva el access_token usando el refresh_token. No requiere autenticación previa
    (el usuario ya no tiene un access_token válido).
    - 200: tokens renovados correctamente.
    - 401: Supabase rechazó el token (expirado, revocado o malformado).
    - 503: Error temporal de red o timeout; el token original puede seguir siendo válido.
    """
    if not data.refresh_token or not data.refresh_token.strip():
        raise HTTPException(status_code=422, detail="refresh_token no puede estar vacío.")

    try:
        resultado = db.refresh_supabase_token(data.refresh_token)
    except RefreshError as e:
        if e.kind == "network":
            raise HTTPException(
                status_code=503,
                detail="Error temporal de red al renovar la sesión. Intenta de nuevo en unos segundos.",
            )
        raise HTTPException(
            status_code=401,
            detail="El refresh token es inválido, expiró o fue revocado. Inicia sesión nuevamente.",
        )

    return {
        "access_token": resultado.access_token,
        "refresh_token": resultado.refresh_token,
        "expires_in": resultado.expires_in,
    }


# --- ENDPOINTS DEL MODULO: COLABORADORES ---
@app.get("/api/sucursal/colaboradores/{id_sucursal}")
def listar_colaboradores(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("colaborador").select("*").eq("id_sucursal", id_sucursal).eq("activo", True).execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.post("/api/sucursal/colaboradores/{id_sucursal}")
def crear_colaborador(id_sucursal: int, data: ColaboradorCreate, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("colaborador").insert({
            "rut": data.rut,
            "nombre": data.nombre,
            "apellido": data.apellido,
            "correo": data.correo,
            "tipo_personal": data.tipo_personal,
            "talla_superior": data.talla_superior,
            "talla_inferior": data.talla_inferior,
            "talla_calzado": data.talla_calzado,
            "genero": data.genero or "no_responde",  # <-- NUEVO
            "id_sucursal": id_sucursal,
            "fecha_ingreso": "now()"
        }).execute()
        return {"status": "success", "data": res.data}
    except Exception as e:
        manejar_error(e, 400)

@app.post("/api/sucursal/colaboradores-masivo/{id_sucursal}")
def crear_colaborador_masivo(id_sucursal: int, data: List[ColaboradorCreate], usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        for col in data:
            correo = col.correo if col.correo and col.correo.strip() else f"sin_correo_{col.rut.replace('.', '').replace('-', '')}@cinepolis.com"
            
            db.client.table("colaborador").insert({
                "rut": col.rut,
                "nombre": col.nombre,
                "apellido": col.apellido,
                "correo": correo,
                "tipo_personal": col.tipo_personal,
                "talla_superior": col.talla_superior,
                "talla_inferior": col.talla_inferior,
                "talla_calzado": col.talla_calzado,
                "genero": col.genero or "no_responde",  # <-- NUEVO
                "id_sucursal": id_sucursal,
                "fecha_ingreso": date.today().isoformat()
            }).execute()
        return {"status": "success", "message": f"{len(data)} colaboradores registrados correctamente."}
    except Exception as e:
        manejar_error(e, 400)

@app.put("/api/sucursal/colaboradores/{id_colaborador}")
def editar_colaborador(id_colaborador: int, data: ColaboradorCreate, usuario_actual: dict = Depends(obtener_usuario_actual)):
    try:
        res_check = db.client.table("colaborador").select("id_sucursal").eq("id_colaborador", id_colaborador).execute()
        if not res_check.data:
            raise HTTPException(status_code=404, detail="Colaborador no encontrado.")
        verificar_acceso_sucursal(usuario_actual, res_check.data[0]["id_sucursal"])

        res = db.client.table("colaborador").update({
            "rut": data.rut,
            "nombre": data.nombre,
            "apellido": data.apellido,
            "correo": data.correo,
            "tipo_personal": data.tipo_personal,
            "talla_superior": data.talla_superior,
            "talla_inferior": data.talla_inferior,
            "talla_calzado": data.talla_calzado,
            "genero": data.genero or "no_responde"  # <-- NUEVO
        }).eq("id_colaborador", id_colaborador).execute()
        return {"status": "success", "data": res.data}
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.delete("/api/sucursal/colaboradores/{id_colaborador}")
def eliminar_colaborador(
    id_colaborador: int,
    accion_dotacion: Optional[str] = None,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    try:
        res_colab = db.client.table("colaborador").select("id_sucursal,activo").eq("id_colaborador", id_colaborador).execute()
        if not res_colab.data:
            raise HTTPException(status_code=404, detail="Colaborador no encontrado.")
        if not res_colab.data[0].get("activo", True):
            raise HTTPException(status_code=404, detail="Colaborador no encontrado.")
        verificar_acceso_sucursal(usuario_actual, res_colab.data[0]["id_sucursal"])

        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "desvinculacion", {
            "p_id_colaborador": id_colaborador,
            "p_id_usuario": usuario_actual["id_usuario"],
            "p_accion_dotacion": accion_dotacion,
        })

        if result.get("status") not in {"success", "warning"}:
            raise RuntimeError("La función de desvinculación de colaborador devolvió una respuesta inesperada.")

        if result["status"] == "warning":
            return {
                "status": "warning",
                "message": result.get("message", "El colaborador tiene dotación activa. Requiere decisión."),
            }

        return {"status": "success", "message": "Colaborador desvinculado y dotación procesada."}
    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=400, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)
    

@app.get("/api/sucursal/preferencias-correo/{id_sucursal}")
def obtener_preferencias_correo(
    id_sucursal: int,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        colaboradores = db.client.table("colaborador").select(
            "id_colaborador,nombre,apellido"
        ).eq("id_sucursal", id_sucursal).eq("activo", True).order("nombre").order("apellido").execute().data
        preferencias = db.client.table("preferencia_correo").select(
            "destinatario_tipo,id_colaborador,tipo_notificacion,habilitada"
        ).eq("id_sucursal", id_sucursal).execute().data

        por_destinatario = {
            "sucursal": {"entrega": True, "salida": True},
            "colaboradores": {
                colaborador["id_colaborador"]: {
                    "entrega": True,
                    "salida": True,
                }
                for colaborador in colaboradores
            },
        }
        for preferencia in preferencias:
            tipo = preferencia["tipo_notificacion"]
            if preferencia["destinatario_tipo"] == "sucursal":
                por_destinatario["sucursal"][tipo] = preferencia["habilitada"]
            elif preferencia["id_colaborador"] in por_destinatario["colaboradores"]:
                por_destinatario["colaboradores"][preferencia["id_colaborador"]][tipo] = preferencia["habilitada"]

        return {
            "sucursal": por_destinatario["sucursal"],
            "colaboradores": [
                {
                    "id_colaborador": colaborador["id_colaborador"],
                    "nombre": " ".join(filter(None, (colaborador["nombre"], colaborador["apellido"]))),
                    **por_destinatario["colaboradores"][colaborador["id_colaborador"]],
                }
                for colaborador in colaboradores
            ],
        }
    except Exception as e:
        manejar_error(e, 500)


def _guardar_preferencias_correo(
    id_sucursal: int,
    id_colaborador: Optional[int],
    data: PreferenciasCorreoRequest,
    usuario_actual: dict,
):
    try:
        resultado = db.client.rpc("actualizar_preferencias_correo", {
            "p_id_sucursal": id_sucursal,
            "p_id_colaborador": id_colaborador,
            "p_entregas": data.entregas,
            "p_salidas": data.salidas,
            "p_id_usuario": usuario_actual["id_usuario"],
        }).execute().data
        if not isinstance(resultado, dict) or resultado.get("status") != "success":
            raise RuntimeError("La función de preferencias de correo devolvió una respuesta inesperada.")
        return {"status": "success"}
    except APIError as e:
        if e.code == "42501":
            raise HTTPException(status_code=403, detail="No tienes permiso para modificar estas preferencias.") from e
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=400, detail=e.message) from e
        manejar_error(e, 400)
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)


@app.put("/api/sucursal/preferencias-correo/{id_sucursal}")
def actualizar_preferencias_correo_sucursal(
    id_sucursal: int,
    data: PreferenciasCorreoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    return _guardar_preferencias_correo(id_sucursal, None, data, usuario_actual)


@app.put("/api/sucursal/preferencias-correo/{id_sucursal}/colaboradores/{id_colaborador}")
def actualizar_preferencias_correo_colaborador(
    id_sucursal: int,
    id_colaborador: int,
    data: PreferenciasCorreoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    return _guardar_preferencias_correo(id_sucursal, id_colaborador, data, usuario_actual)


# --- ENDPOINTS DEL MODULO: PRODUCTOS Y CATÁLOGO ---
@app.get("/api/sucursal/productos-catalogo")
def obtener_productos_catalogo(usuario_actual: dict = Depends(obtener_usuario_actual)):
    try:
        res = db.client.table("producto_catalogo").select("*").eq("activo", True)\
            .order("nombre_item").order("talla").execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.get("/api/superadmin/productos-catalogo")
def superadmin_listar_productos_catalogo(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("producto_catalogo").select("*")\
            .order("nombre_item").order("talla").execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

def _normalizar_producto_catalogo(data: ProductoCatalogoRequest) -> dict:
    producto = {
        "nombre_item": data.nombre_item.strip(),
        "categoria": data.categoria.strip(),
        "tipo_prenda": data.tipo_prenda,
        "talla": data.talla.strip(),
        "precio_unitario": data.precio_unitario,
        "tiene_variacion_genero": data.tiene_variacion_genero,
    }
    if not producto["nombre_item"] or not producto["categoria"] or not producto["talla"]:
        raise HTTPException(status_code=422, detail="Nombre, categoría y talla no pueden quedar vacíos.")
    return producto

def _manejar_error_producto_catalogo(error: Exception):
    if isinstance(error, APIError) and error.code == "P0001" and error.message:
        raise HTTPException(status_code=409, detail=error.message) from error
    if isinstance(error, APIError) and error.code == "P0002":
        raise HTTPException(status_code=404, detail="Producto no encontrado.") from error
    manejar_error(error, 400)

@app.post("/api/superadmin/productos-catalogo", status_code=201)
def superadmin_crear_producto_catalogo(data: ProductoCatalogoRequest, usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    producto = _normalizar_producto_catalogo(data)
    try:
        res = db.client.table("producto_catalogo").insert(producto).select("*").execute()
        if not res.data:
            raise RuntimeError("No se recibió el producto creado desde la base de datos.")
        return res.data[0]
    except Exception as e:
        _manejar_error_producto_catalogo(e)

@app.put("/api/superadmin/productos-catalogo/{id_producto}")
def superadmin_actualizar_producto_catalogo(
    id_producto: int,
    data: ProductoCatalogoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if id_producto <= 0:
        raise HTTPException(status_code=400, detail="ID de producto inválido.")
    producto = _normalizar_producto_catalogo(data)
    try:
        res = db.client.rpc("actualizar_producto_catalogo_atomico", {
            "p_id_producto": id_producto,
            "p_nombre_item": producto["nombre_item"],
            "p_categoria": producto["categoria"],
            "p_tipo_prenda": producto["tipo_prenda"],
            "p_talla": producto["talla"],
            "p_precio_unitario": producto["precio_unitario"],
            "p_tiene_variacion_genero": producto["tiene_variacion_genero"],
            "p_id_usuario": usuario_actual["id_usuario"],
        }).execute()
        if not isinstance(res.data, dict) or not res.data.get("id_producto"):
            raise RuntimeError("La función de actualización de producto devolvió una respuesta inesperada.")
        return res.data
    except Exception as e:
        _manejar_error_producto_catalogo(e)

@app.patch("/api/superadmin/productos-catalogo/{id_producto}/estado")
def superadmin_cambiar_estado_producto_catalogo(
    id_producto: int,
    data: ProductoCatalogoEstadoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if id_producto <= 0:
        raise HTTPException(status_code=400, detail="ID de producto inválido.")
    try:
        res = db.client.table("producto_catalogo").update({"activo": data.activo})\
            .eq("id_producto", id_producto).select("*").execute()
        if not res.data:
            raise HTTPException(status_code=404, detail="Producto no encontrado.")
        return res.data[0]
    except HTTPException:
        raise
    except Exception as e:
        _manejar_error_producto_catalogo(e)


# --- ENDPOINTS DEL MODULO: INVENTARIO / STOCK ---
def _reporte_conciliacion(id_sucursal: Optional[int], offset: int, limit: int):
    try:
        items = db.client.rpc("reporte_conciliacion_inventario", {
            "p_id_sucursal": id_sucursal,
            "p_offset": offset,
            "p_limit": limit + 1,
        }).execute().data
        if not isinstance(items, list):
            raise RuntimeError("Respuesta inesperada del reporte de conciliación.")
        return {"items": items[:limit], "offset": offset, "limit": limit, "has_more": len(items) > limit}
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/sucursal/{id_sucursal}/conciliacion-inventario")
def conciliacion_inventario_sucursal(
    id_sucursal: int,
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    return _reporte_conciliacion(id_sucursal, offset, limit)


@app.get("/api/superadmin/conciliacion-inventario")
def conciliacion_inventario_superadmin(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    return _reporte_conciliacion(None, offset, limit)


@app.get("/api/configuracion/conteos-iniciales")
def configuracion_conteos_iniciales(usuario_actual: dict = Depends(obtener_usuario_actual)):
    habilitado = os.getenv("SGI_CONTEOS_INICIALES_ENABLED", "false").strip().lower()
    if habilitado not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de conteos inválida.")
    saldos = os.getenv("SGI_CONCILIACION_SALDOS_ENABLED", "false").strip().lower()
    if saldos not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de conciliación inválida.")
    return {"habilitado": habilitado == "true", "saldos_habilitados": saldos == "true"}


def _requerir_conteos_iniciales(usuario: dict):
    if not configuracion_conteos_iniciales(usuario)["habilitado"]:
        raise HTTPException(status_code=503, detail="Los conteos iniciales están deshabilitados.")


def _consultar_saldo_conciliacion(id_conteo: int, id_sucursal: Optional[int], usuario: dict):
    configuracion = configuracion_conteos_iniciales(usuario)
    if not configuracion["habilitado"] or not configuracion["saldos_habilitados"]:
        raise HTTPException(status_code=503, detail="Los saldos de conciliación están deshabilitados.")
    if id_conteo <= 0:
        raise HTTPException(status_code=400, detail="ID de conteo inválido.")
    try:
        resultado = db.client.rpc("reporte_saldo_conciliacion", {
            "p_id": id_conteo, "p_sucursal": id_sucursal,
        }).execute().data
        if resultado is None:
            raise HTTPException(status_code=404, detail="Conteo no encontrado.")
        if (not isinstance(resultado, dict) or resultado.get("id_conteo") != id_conteo
                or not isinstance(resultado.get("saldo"), dict)
                or resultado["saldo"].get("estado") not in (
                    "NO_APROBADO", "SIN_COBERTURA", "CONTEO_MODIFICADO",
                    "CAMBIOS_NO_CLASIFICADOS", "SALDO_TEORICO_NEGATIVO",
                    "MOVIMIENTOS_CLASIFICADOS", "SIN_CAMBIOS",
                )):
            raise RuntimeError("Respuesta inesperada del saldo de conciliación.")
        return resultado
    except HTTPException:
        raise
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/sucursal/{id_sucursal}/conteos-iniciales/{id_conteo}/saldo")
def saldo_conciliacion_sucursal(
    id_sucursal: int, id_conteo: int, usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    return _consultar_saldo_conciliacion(id_conteo, id_sucursal, usuario_actual)


@app.get("/api/superadmin/conteos-iniciales/{id_conteo}/saldo")
def saldo_conciliacion_superadmin(
    id_conteo: int, usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    return _consultar_saldo_conciliacion(id_conteo, None, usuario_actual)


def _manejar_error_conteo_inicial(error: APIError):
    if error.code == "42501":
        raise HTTPException(status_code=403, detail="No tienes permiso para esta operación.") from error
    if error.code == "P0002":
        raise HTTPException(status_code=404, detail=error.message) from error
    if error.code == "P0001":
        raise HTTPException(status_code=409, detail=error.message) from error
    if error.code == "23505":
        raise HTTPException(status_code=409, detail="Ya existe un conteo abierto o una clave utilizada.") from error
    manejar_error(error, 500)


def _ejecutar_conteo_inicial(nombre: str, parametros: dict):
    try:
        resultado = db.client.rpc(nombre, parametros).execute().data
        if not isinstance(resultado, dict) or resultado.get("status") != "success":
            raise RuntimeError("Respuesta inesperada al procesar el conteo inicial.")
        return resultado
    except APIError as error:
        _manejar_error_conteo_inicial(error)
    except Exception as error:
        manejar_error(error, 500)


def _listar_conteos_iniciales(id_sucursal: Optional[int], offset: int, limit: int):
    try:
        consulta = db.client.table("conteo_inicial_conciliacion").select(
            "id,id_sucursal,id_producto,talla,fecha_inicio,instantanea,estado,"
            "stock_contado,dotacion_contada,fecha_envio,fecha_resolucion,observacion,"
            "sucursal_usuaria!id_sucursal(nombre_suc),producto_catalogo(nombre_item)"
        )
        if id_sucursal is not None:
            consulta = consulta.eq("id_sucursal", id_sucursal)
        items = consulta.order("id", desc=True).range(offset, offset + limit).execute().data
        if not isinstance(items, list):
            raise RuntimeError("Respuesta inesperada al listar conteos iniciales.")
        return {"items": items[:limit], "offset": offset, "limit": limit, "has_more": len(items) > limit}
    except Exception as error:
        manejar_error(error, 500)


def _verificar_conteo_sucursal(id_sucursal: int, id_conteo: int):
    try:
        filas = db.client.table("conteo_inicial_conciliacion").select("id")\
            .eq("id", id_conteo).eq("id_sucursal", id_sucursal).execute().data
        if not filas:
            raise HTTPException(status_code=404, detail="Conteo no encontrado en esta sucursal.")
    except HTTPException:
        raise
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/sucursal/{id_sucursal}/conteos-iniciales")
def listar_conteos_iniciales_sucursal(
    id_sucursal: int,
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    _requerir_conteos_iniciales(usuario_actual)
    return _listar_conteos_iniciales(id_sucursal, offset, limit)


@app.post("/api/sucursal/{id_sucursal}/conteos-iniciales")
def iniciar_conteo_inicial_sucursal(
    id_sucursal: int,
    data: InicioConteoInicialRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    _requerir_conteos_iniciales(usuario_actual)
    if not data.talla.strip():
        raise HTTPException(status_code=422, detail="La talla es obligatoria.")
    return _ejecutar_conteo_inicial("iniciar_conteo_inicial", {
        "p_clave": idempotency_key, "p_sucursal": id_sucursal,
        "p_producto": data.id_producto, "p_talla": data.talla.strip(),
        "p_usuario": usuario_actual["id_usuario"],
    })


@app.post("/api/sucursal/{id_sucursal}/conteos-iniciales/{id_conteo}/enviar")
def enviar_conteo_inicial_sucursal(
    id_sucursal: int,
    id_conteo: int,
    data: EnvioConteoInicialRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    _requerir_conteos_iniciales(usuario_actual)
    _verificar_conteo_sucursal(id_sucursal, id_conteo)
    return _ejecutar_conteo_inicial("enviar_conteo_inicial", {
        "p_clave": idempotency_key, "p_id": id_conteo,
        "p_usuario": usuario_actual["id_usuario"], "p_stock": data.stock,
        "p_dotacion": [item.model_dump() for item in data.dotacion],
    })


@app.post("/api/sucursal/{id_sucursal}/conteos-iniciales/{id_conteo}/cancelar")
def cancelar_conteo_inicial_sucursal(
    id_sucursal: int,
    id_conteo: int,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    _requerir_conteos_iniciales(usuario_actual)
    _verificar_conteo_sucursal(id_sucursal, id_conteo)
    return _ejecutar_conteo_inicial("resolver_conteo_inicial", {
        "p_clave": idempotency_key, "p_id": id_conteo,
        "p_usuario": usuario_actual["id_usuario"], "p_estado": "CANCELADO", "p_observacion": None,
    })


@app.get("/api/superadmin/conteos-iniciales")
def listar_conteos_iniciales_admin(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    _requerir_conteos_iniciales(usuario_actual)
    return _listar_conteos_iniciales(None, offset, limit)


@app.post("/api/superadmin/conteos-iniciales/{id_conteo}/resolver")
def resolver_conteo_inicial_admin(
    id_conteo: int,
    data: ResolucionConteoInicialRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    _requerir_conteos_iniciales(usuario_actual)
    return _ejecutar_conteo_inicial("resolver_conteo_inicial", {
        "p_clave": idempotency_key, "p_id": id_conteo,
        "p_usuario": usuario_actual["id_usuario"], "p_estado": data.estado,
        "p_observacion": data.observacion.strip() if data.observacion else None,
    })


@app.get("/api/superadmin/monitoreo")
def obtener_monitoreo(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        resumen = monitor_operativo.resumen()
    except (OSError, sqlite3.Error):
        logging.getLogger(__name__).error("No se pudo leer el registro operativo local.")
        raise HTTPException(status_code=503, detail="No se pudo leer el monitoreo local.")
    try:
        lista = db.client.storage.from_(CSV_STORAGE_BUCKET).list(
            "", options={"limit": 1, "offset": 0}
        )
        if not isinstance(lista, list):
            raise RuntimeError("Respuesta inválida de Storage.")
        estado_storage = "lectura_disponible"
    except Exception:
        logging.getLogger(__name__).warning("Falló la comprobación de lectura de Storage.")
        estado_storage = "lectura_no_disponible"
    resumen["storage"] = {
        "estado": estado_storage,
        "comprobado_en": datetime.now(timezone.utc).isoformat(),
    }
    return resumen


@app.post("/api/superadmin/monitoreo/respaldo-verificado")
def declarar_respaldo_verificado(
    data: RespaldoVerificadoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if data.fecha_respaldo.utcoffset() is None or data.fecha_respaldo > datetime.now(timezone.utc):
        raise HTTPException(status_code=422, detail="La fecha del respaldo debe tener zona horaria y no ser futura.")
    try:
        fecha = monitor_operativo.registrar_respaldo_manual(data.fecha_respaldo)
    except (OSError, sqlite3.Error):
        logging.getLogger(__name__).error("No se pudo registrar la declaración de respaldo.")
        raise HTTPException(status_code=503, detail="No se pudo registrar la declaración de respaldo.")
    return {"declarado_en": fecha}


@app.get("/api/superadmin/correos-entregas")
def listar_correos_entregas(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    habilitado = os.getenv("SGI_MONITOREAR_COLA_CORREO", "false").strip().lower()
    if habilitado not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de monitoreo de correo inválida.")
    if habilitado == "false":
        return {"disponible": False}
    try:
        configuracion = db.client.table("configuracion_correo").select("capturar_entregas")\
            .eq("id", 1).execute().data
        if not isinstance(configuracion, list) or len(configuracion) != 1:
            raise RuntimeError("Configuración de correo no disponible.")
        filas = db.client.table("cola_correo_entrega").select(
            "id,id_entrega,destinatario_tipo,estado,intentos,fecha_actualizacion,version"
        ).in_("estado", ["PENDIENTE", "ENVIANDO", "REVISION", "SIN_DESTINATARIO"])\
            .order("id", desc=True).range(offset, offset + limit).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de la cola de correos.")
        return {
            "disponible": True,
            "captura_habilitada": configuracion[0]["capturar_entregas"],
            "items": filas[:limit], "offset": offset, "limit": limit,
            "has_more": len(filas) > limit,
        }
    except Exception as error:
        manejar_error(error, 500)


@app.post("/api/superadmin/correos-entregas/{id_correo}/resolver")
def resolver_correo_entrega(
    id_correo: int,
    data: ResolucionCorreoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if os.getenv("SGI_MONITOREAR_COLA_CORREO", "false").strip().lower() != "true":
        raise HTTPException(status_code=503, detail="La gestión de correos está deshabilitada.")
    if id_correo <= 0:
        raise HTTPException(status_code=422, detail="Correo inválido.")
    if data.accion == "CORREGIR_DESTINATARIO":
        try:
            _direccion(data.destinatario)
        except ValueError:
            raise HTTPException(status_code=422, detail="La dirección de correo no es válida.")
        if data.destinatario.lower().startswith("sin_correo_") and data.destinatario.lower().endswith("@cinepolis.com"):
            raise HTTPException(status_code=422, detail="La dirección de correo no es válida.")
    elif data.destinatario is not None:
        raise HTTPException(status_code=422, detail="Esta acción no admite un destinatario.")
    try:
        resultado = db.client.rpc("resolver_correo_entrega", {
            "p_id": id_correo, "p_version": data.version,
            "p_id_usuario": usuario_actual["id_usuario"], "p_accion": data.accion,
            "p_destinatario": data.destinatario,
        }).execute().data
    except APIError as error:
        logging.getLogger(__name__).warning("No se pudo resolver un correo; código de base: %s.", error.code)
        if error.code == "P0001":
            raise HTTPException(status_code=400, detail="No se pudo resolver el correo; verifica los datos y destinatarios.")
        if error.code == "42501":
            raise HTTPException(status_code=403, detail="Se requiere un administrador activo.")
        raise HTTPException(status_code=503, detail="No se pudo resolver el correo.")
    except Exception:
        logging.getLogger(__name__).error("No se pudo comunicar con la cola de correos.")
        raise HTTPException(status_code=503, detail="No se pudo confirmar la resolución; actualiza la lista antes de intentar nuevamente.")
    if not isinstance(resultado, dict):
        raise HTTPException(status_code=503, detail="Respuesta inválida; actualiza la lista antes de intentar nuevamente.")
    if resultado.get("status") == "conflict":
        raise HTTPException(status_code=409, detail="El correo cambió o ya fue resuelto. Actualiza la lista.")
    if resultado.get("status") != "success":
        raise HTTPException(status_code=503, detail="Respuesta inválida; actualiza la lista antes de intentar nuevamente.")
    return resultado


@app.get("/api/superadmin/correos-salidas")
def listar_correos_salidas(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    habilitado = os.getenv("SGI_MONITOREAR_COLA_CORREO", "false").strip().lower()
    if habilitado not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de monitoreo de correo inválida.")
    if habilitado == "false":
        return {"disponible": False}
    try:
        configuracion = db.client.table("configuracion_correo").select("capturar_salidas")\
            .eq("id", 1).execute().data
        if not isinstance(configuracion, list) or len(configuracion) != 1:
            raise RuntimeError("Configuración de correo no disponible.")
        filas = db.client.table("cola_correo_salida").select(
            "id,id_salida,destinatario_tipo,estado,intentos,fecha_actualizacion,version"
        ).in_("estado", ["PENDIENTE", "ENVIANDO", "REVISION", "SIN_DESTINATARIO"])\
            .order("id", desc=True).range(offset, offset + limit).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de la cola de correos.")
        return {
            "disponible": True,
            "captura_habilitada": configuracion[0]["capturar_salidas"],
            "items": filas[:limit], "offset": offset, "limit": limit,
            "has_more": len(filas) > limit,
        }
    except Exception as error:
        manejar_error(error, 500)


@app.post("/api/superadmin/correos-salidas/{id_correo}/resolver")
def resolver_correo_salida(
    id_correo: int,
    data: ResolucionCorreoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if os.getenv("SGI_MONITOREAR_COLA_CORREO", "false").strip().lower() != "true":
        raise HTTPException(status_code=503, detail="La gestión de correos está deshabilitada.")
    if id_correo <= 0:
        raise HTTPException(status_code=422, detail="Correo inválido.")
    if data.accion == "CORREGIR_DESTINATARIO":
        try:
            _direccion(data.destinatario)
        except ValueError:
            raise HTTPException(status_code=422, detail="La dirección de correo no es válida.")
        if data.destinatario.lower().startswith("sin_correo_") and data.destinatario.lower().endswith("@cinepolis.com"):
            raise HTTPException(status_code=422, detail="La dirección de correo no es válida.")
    elif data.destinatario is not None:
        raise HTTPException(status_code=422, detail="Esta acción no admite un destinatario.")
    try:
        resultado = db.client.rpc("resolver_correo_salida", {
            "p_id": id_correo, "p_version": data.version,
            "p_id_usuario": usuario_actual["id_usuario"], "p_accion": data.accion,
            "p_destinatario": data.destinatario,
        }).execute().data
    except APIError as error:
        logging.getLogger(__name__).warning("No se pudo resolver un correo de salida; código de base: %s.", error.code)
        if error.code == "P0001":
            raise HTTPException(status_code=400, detail="No se pudo resolver el correo; verifica los datos y destinatarios.")
        if error.code == "42501":
            raise HTTPException(status_code=403, detail="Se requiere un administrador activo.")
        raise HTTPException(status_code=503, detail="No se pudo resolver el correo.")
    except Exception:
        logging.getLogger(__name__).error("No se pudo comunicar con la cola de correos de salidas.")
        raise HTTPException(status_code=503, detail="No se pudo confirmar la resolución; actualiza la lista antes de intentar nuevamente.")
    if not isinstance(resultado, dict):
        raise HTTPException(status_code=503, detail="Respuesta inválida; actualiza la lista antes de intentar nuevamente.")
    if resultado.get("status") == "conflict":
        raise HTTPException(status_code=409, detail="El correo cambió o ya fue resuelto. Actualiza la lista.")
    if resultado.get("status") != "success":
        raise HTTPException(status_code=503, detail="Respuesta inválida; actualiza la lista antes de intentar nuevamente.")
    return resultado


@app.get("/api/sucursal/inventario-completo/{id_sucursal}")
def obtener_inventario_completo(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("inventario_stock")\
            .select("*, producto_catalogo(*)")\
            .eq("id_sucursal", id_sucursal)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

def _actualizar_umbral_alerta_stock(id_sucursal: int, id_stock: int, umbral: int) -> dict:
    if id_stock <= 0:
        raise HTTPException(status_code=400, detail="ID de registro de inventario inválido.")
    try:
        resultado = db.client.table("inventario_stock")\
            .update({"umbral_stock_bajo": umbral})\
            .eq("id_stock", id_stock)\
            .eq("id_sucursal", id_sucursal)\
            .select("id_stock, id_sucursal, umbral_stock_bajo")\
            .execute()
        if not resultado.data:
            raise HTTPException(status_code=404, detail="Registro de inventario no encontrado.")
        return resultado.data[0]
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.put("/api/sucursal/inventario/{id_sucursal}/{id_stock}/umbral-alerta")
def actualizar_umbral_alerta_stock(
    id_sucursal: int,
    id_stock: int,
    data: UmbralStockBajoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    return _actualizar_umbral_alerta_stock(id_sucursal, id_stock, data.umbral_stock_bajo)

@app.put("/api/superadmin/inventario/{id_sucursal}/{id_stock}/umbral-alerta")
def superadmin_actualizar_umbral_alerta_stock(
    id_sucursal: int,
    id_stock: int,
    data: UmbralStockBajoRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    return _actualizar_umbral_alerta_stock(id_sucursal, id_stock, data.umbral_stock_bajo)

def _manejar_error_ajuste_inventario(error: APIError):
    if error.code == "P0002":
        raise HTTPException(status_code=404, detail=error.message) from error
    if error.code == "P0001":
        raise HTTPException(status_code=409, detail=error.message) from error
    manejar_error(error, 500)


@app.post("/api/sucursal/{id_sucursal}/ajustes-inventario")
def solicitar_ajuste_inventario(
    id_sucursal: int,
    data: SolicitudAjusteInventarioRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    if not data.motivo.strip():
        raise HTTPException(status_code=422, detail="El motivo es obligatorio.")
    try:
        result = _rpc_operativa("solicitar_ajuste_inventario", {
            "p_clave": idempotency_key,
            "p_id_stock": data.id_stock,
            "p_id_sucursal": id_sucursal,
            "p_id_usuario": usuario_actual["id_usuario"],
            "p_cantidad_sistema": data.cantidad_sistema,
            "p_version_conteo": data.version_conteo,
            "p_cantidad_contada": data.cantidad_contada,
            "p_motivo": data.motivo.strip(),
        }, "solicitar_ajuste").data
        if not isinstance(result, dict) or result.get("status") != "success":
            raise RuntimeError("Respuesta inesperada al solicitar el ajuste.")
        return result
    except APIError as error:
        _manejar_error_ajuste_inventario(error)
    except Exception as error:
        manejar_error(error, 500)


def _listar_ajustes_inventario(id_sucursal: Optional[int], offset: int, limit: int):
    query = db.client.table("solicitud_ajuste_inventario").select(
        "*, inventario_stock(id_producto,talla,producto_catalogo(nombre_item)),"
        "sucursal_usuaria!id_sucursal(nombre_suc)"
    )
    if id_sucursal is not None:
        query = query.eq("id_sucursal", id_sucursal)
    return query.order("fecha_solicitud", desc=True).order("id_solicitud", desc=True)\
        .range(offset, offset + limit - 1).execute().data


@app.get("/api/sucursal/{id_sucursal}/ajustes-inventario")
def listar_ajustes_sucursal(
    id_sucursal: int,
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        return _listar_ajustes_inventario(id_sucursal, offset, limit)
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/superadmin/ajustes-inventario")
def listar_ajustes_superadmin(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    try:
        return _listar_ajustes_inventario(None, offset, limit)
    except Exception as error:
        manejar_error(error, 500)


@app.put("/api/superadmin/ajustes-inventario/{id_solicitud}/resolver")
def resolver_ajuste_inventario(
    id_solicitud: int,
    data: ResolucionAjusteInventarioRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    if id_solicitud <= 0:
        raise HTTPException(status_code=422, detail="Solicitud inválida.")
    try:
        result = _rpc_operativa("resolver_ajuste_inventario", {
            "p_clave": idempotency_key,
            "p_id_solicitud": id_solicitud,
            "p_id_usuario": usuario_actual["id_usuario"],
            "p_estado": data.estado,
            "p_observacion": data.observacion_resolucion.strip(),
        }, "resolver_ajuste").data
        if not isinstance(result, dict) or result.get("status") != "success":
            raise RuntimeError("Respuesta inesperada al resolver el ajuste.")
        return result
    except APIError as error:
        _manejar_error_ajuste_inventario(error)
    except Exception as error:
        manejar_error(error, 500)

@app.get("/api/sucursal/inventario-disponible/{id_sucursal}")
def obtener_inventario_disponible(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("inventario_stock")\
            .select("*, producto_catalogo(*)")\
            .eq("id_sucursal", id_sucursal)\
            .gt("cantidad_disponible", 0)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)
    

@app.get("/api/sucursal/dotacion-consolidada/{id_sucursal}")
def obtener_dotacion_consolidada(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("colaborador_stock_dotacion")\
            .select("*, colaborador!inner(*), producto_catalogo(*)")\
            .eq("colaborador.id_sucursal", id_sucursal)\
            .gt("cantidad_en_uso", 0)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.get("/api/superadmin/dotacion-consolidada-global")
def obtener_dotacion_consolidada_global(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        # ✅ CORREGIDO: sucursal_usuaria anidado dentro de colaborador
        res = db.client.table("colaborador_stock_dotacion")\
            .select("*, producto_catalogo(*), colaborador(*, sucursal_usuaria(nombre_suc))")\
            .gt("cantidad_en_uso", 0)\
            .execute()
        return res.data
    except Exception as e:
        # ✅ AQUÍ ESTÁ EL EXCEPT QUE FALTABA
        manejar_error(e, 500)
    
@app.get("/api/sucursal/dotacion-colaborador/{id_colaborador}")
def obtener_dotacion_colaborador(id_colaborador: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    try:
        res_colab = db.client.table("colaborador").select("id_sucursal").eq("id_colaborador", id_colaborador).execute()
        if not res_colab.data:
            raise HTTPException(status_code=404, detail="Colaborador no encontrado.")
        verificar_acceso_sucursal(usuario_actual, res_colab.data[0]["id_sucursal"])

        res = db.client.table("colaborador_stock_dotacion")\
            .select("*, producto_catalogo(*)")\
            .eq("id_colaborador", id_colaborador)\
            .gt("cantidad_en_uso", 0)\
            .execute()
        return res.data
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 500)


# --- BÚSQUEDA GLOBAL / POR SUCURSAL ---
@app.get("/api/busqueda-global")
def buscar_registros(
    q: str = Query(min_length=2, max_length=100),
    tipo: Literal[
        "todos",
        "colaboradores",
        "facturas",
        "entregas",
        "salidas",
        "anulaciones",
        "traspasos",
    ] = "todos",
    offset: int = Query(default=0, ge=0, le=5000),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    termino = _normalizar_termino_busqueda(q)
    id_sucursal = None if usuario_actual["rol"] == "admin" else usuario_actual["id_suc"]
    limite_consulta = offset + limit + 1
    resultados = []

    def consultar(tabla, seleccion, campos_texto, campos_numericos, campo_id, campo_fecha, campos_sucursal):
        return _consultar_busqueda_global(
            tabla=tabla,
            seleccion=seleccion,
            campos_texto=campos_texto,
            campos_numericos=campos_numericos,
            campo_id=campo_id,
            campo_fecha=campo_fecha,
            termino=termino,
            id_sucursal=id_sucursal,
            campos_sucursal=campos_sucursal,
            limite=limite_consulta,
        )

    def relacion(fila, nombre):
        valor = fila.get(nombre)
        if isinstance(valor, list):
            return valor[0] if valor else {}
        return valor if isinstance(valor, dict) else {}

    def nombre_sucursal(fila, id_field="id_sucursal", relation_field="sucursal_usuaria"):
        sucursal = relacion(fila, relation_field)
        return sucursal.get("nombre_suc") or f"Sede #{fila.get(id_field, '—')}"

    try:
        if tipo in ("todos", "colaboradores"):
            filas = consultar(
                "colaborador",
                "id_colaborador,nombre,apellido,rut,activo,fecha_ingreso,fecha_registro,id_sucursal,sucursal_usuaria(nombre_suc)",
                ["nombre", "apellido", "rut"],
                ["id_colaborador"],
                "id_colaborador",
                "fecha_registro",
                ("id_sucursal",),
            )
            for fila in filas:
                resultados.append({
                    "tipo": "Colaborador",
                    "id": fila.get("id_colaborador"),
                    "fecha": fila.get("fecha_registro") or fila.get("fecha_ingreso"),
                    "titulo": f"{fila.get('nombre', '')} {fila.get('apellido', '')}".strip(),
                    "detalle": fila.get("rut") or "Sin RUT",
                    "estado": "Activo" if fila.get("activo") else "Inactivo",
                    "sucursal": nombre_sucursal(fila),
                })

        if tipo in ("todos", "facturas"):
            usar_vigentes = configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]
            filas = consultar(
                "factura_datos_vigentes" if usar_vigentes else "factura_ingreso",
                ("id_factura,correlativo_factura,rut_proveedor,nombre_proveedor,fecha_ingreso,id_sucursal,nombre_suc"
                 if usar_vigentes else
                 "id_factura,correlativo_factura,rut_proveedor,nombre_proveedor,fecha_ingreso,id_sucursal,sucursal_usuaria!factura_ingreso_id_sucursal_fkey(nombre_suc)"),
                ["nombre_proveedor", "rut_proveedor"],
                ["id_factura", "correlativo_factura"],
                "id_factura",
                "fecha_ingreso",
                ("id_sucursal",),
            )
            for fila in filas:
                resultados.append({
                    "tipo": "Factura",
                    "id": fila.get("id_factura"),
                    "fecha": fila.get("fecha_ingreso"),
                    "titulo": f"Factura #{fila.get('correlativo_factura', fila.get('id_factura'))}",
                    "detalle": f"{fila.get('nombre_proveedor') or 'Proveedor sin nombre'} · {fila.get('rut_proveedor') or 'Sin RUT'}",
                    "estado": "Registrada",
                    "sucursal": fila.get("nombre_suc") or nombre_sucursal(fila),
                })

        if tipo in ("todos", "entregas"):
            filas = consultar(
                "entrega_insumo",
                "id_entrega,fecha_entrega,id_sucursal,motivo,colaborador(nombre,apellido,rut),detalle_entrega(cantidad,talla,producto_catalogo(nombre_item)),sucursal_usuaria!entrega_insumo_id_sucursal_fkey(nombre_suc)",
                ["motivo"],
                ["id_entrega"],
                "id_entrega",
                "fecha_entrega",
                ("id_sucursal",),
            )
            for fila in filas:
                colaborador = relacion(fila, "colaborador")
                detalles = fila.get("detalle_entrega") or []
                resumen = ", ".join(
                    f"{relacion(item, 'producto_catalogo').get('nombre_item', 'Prenda')} "
                    f"{item.get('talla', '')} × {item.get('cantidad', 0)}"
                    for item in detalles[:3]
                )
                if len(detalles) > 3:
                    resumen += f" y {len(detalles) - 3} más"
                resultados.append({
                    "tipo": "Entrega",
                    "id": fila.get("id_entrega"),
                    "fecha": fila.get("fecha_entrega"),
                    "titulo": f"{colaborador.get('nombre', '')} {colaborador.get('apellido', '')}".strip() or f"Entrega #{fila.get('id_entrega')}",
                    "detalle": " · ".join(valor for valor in (
                        colaborador.get("rut"),
                        resumen,
                        fila.get("motivo"),
                    ) if valor) or "Sin detalle",
                    "estado": "Registrada",
                    "sucursal": nombre_sucursal(fila),
                })

        if tipo in ("todos", "salidas"):
            filas = consultar(
                "salida_stock",
                "id_salida,fecha_salida,id_sucursal_origen,tipo_salida,motivo,id_colaborador,id_producto,talla,cantidad,colaborador:colaborador!salida_stock_id_colaborador_fkey(nombre,apellido),producto:producto_catalogo!salida_stock_id_producto_fkey(nombre_item),sucursal_usuaria!salida_stock_id_sucursal_origen_fkey(nombre_suc)",
                ["tipo_salida", "motivo"],
                ["id_salida"],
                "id_salida",
                "fecha_salida",
                ("id_sucursal_origen",),
            )
            for fila in filas:
                colaborador = relacion(fila, "colaborador")
                producto = relacion(fila, "producto")
                resultados.append({
                    "tipo": "Salida",
                    "id": fila.get("id_salida"),
                    "fecha": fila.get("fecha_salida"),
                    "titulo": f"{fila.get('tipo_salida') or 'Salida'} · {producto.get('nombre_item') or 'Producto'}",
                    "detalle": " · ".join(valor for valor in (
                        f"{colaborador.get('nombre', '')} {colaborador.get('apellido', '')}".strip() or None,
                        f"{fila.get('talla', '')} × {fila.get('cantidad', 0)}",
                        fila.get("motivo"),
                    ) if valor),
                    "estado": "Registrada",
                    "sucursal": nombre_sucursal(fila, "id_sucursal_origen"),
                })

        if tipo in ("todos", "anulaciones"):
            filas = consultar(
                "anulacion_factura_solicitud",
                "id_solicitud,folio_factura,rut_proveedor,nombre_proveedor,fecha_solicitud,id_sucursal,estado,motivo,sucursal_usuaria!anulacion_factura_solicitud_id_sucursal_fkey(nombre_suc)",
                ["rut_proveedor", "nombre_proveedor", "motivo", "estado"],
                ["id_solicitud", "folio_factura"],
                "id_solicitud",
                "fecha_solicitud",
                ("id_sucursal",),
            )
            for fila in filas:
                resultados.append({
                    "tipo": "Anulación",
                    "id": fila.get("id_solicitud"),
                    "fecha": fila.get("fecha_solicitud"),
                    "titulo": f"Factura #{fila.get('folio_factura', '—')}",
                    "detalle": " · ".join(valor for valor in (
                        fila.get("nombre_proveedor"),
                        fila.get("rut_proveedor"),
                        fila.get("motivo"),
                    ) if valor) or "Sin detalle",
                    "estado": fila.get("estado") or "Sin estado",
                    "sucursal": nombre_sucursal(fila),
                })

        if tipo in ("todos", "traspasos"):
            consultas_transferencia = (
                (
                    "transferencia_stock_solicitud",
                    "id_solicitud,id_sucursal_origen,id_sucursal_destino,id_producto,talla,cantidad,motivo,estado,fecha_solicitud,producto_catalogo(nombre_item),origen:sucursal_usuaria!id_sucursal_origen(nombre_suc),destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)",
                    ["motivo", "estado"],
                    ["id_solicitud"],
                    "fecha_solicitud",
                    "stock",
                ),
                (
                    "transferencia_colaborador_solicitud",
                    "id_solicitud,id_sucursal_origen,id_sucursal_destino,id_colaborador,motivo,estado,fecha_solicitud,colaborador(nombre,apellido,rut),origen:sucursal_usuaria!id_sucursal_origen(nombre_suc),destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)",
                    ["motivo", "estado"],
                    ["id_solicitud"],
                    "fecha_solicitud",
                    "colaborador",
                ),
                (
                    "transferencia_lote",
                    "id_lote,id_sucursal_origen,id_sucursal_destino,motivo,estado,fecha_envio,origen:sucursal_usuaria!id_sucursal_origen(nombre_suc),destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)",
                    ["motivo", "estado"],
                    ["id_lote"],
                    "fecha_envio",
                    "lote",
                ),
            )
            for tabla, seleccion, campos, ids, campo_fecha, subtipo in consultas_transferencia:
                campo_id = "id_lote" if subtipo == "lote" else "id_solicitud"
                filas = consultar(
                    tabla,
                    seleccion,
                    campos,
                    ids,
                    campo_id,
                    campo_fecha,
                    ("id_sucursal_origen", "id_sucursal_destino"),
                )
                for fila in filas:
                    origen = relacion(fila, "origen").get("nombre_suc") or f"Sede #{fila.get('id_sucursal_origen', '—')}"
                    destino = relacion(fila, "destino").get("nombre_suc") or f"Sede #{fila.get('id_sucursal_destino', '—')}"
                    if subtipo == "stock":
                        producto = relacion(fila, "producto_catalogo")
                        titulo = f"Stock · {producto.get('nombre_item') or 'Producto'}"
                        detalle = f"{fila.get('talla', '')} × {fila.get('cantidad', 0)} · {fila.get('motivo') or 'Sin motivo'}"
                    elif subtipo == "colaborador":
                        colaborador = relacion(fila, "colaborador")
                        titulo = f"Colaborador · {colaborador.get('nombre', '')} {colaborador.get('apellido', '')}".strip()
                        detalle = " · ".join(valor for valor in (
                            colaborador.get("rut"),
                            fila.get("motivo"),
                        ) if valor) or "Sin detalle"
                    else:
                        titulo = f"Lote de transferencia #{fila.get('id_lote')}"
                        detalle = fila.get("motivo") or "Sin motivo"
                    resultados.append({
                        "tipo": "Traspaso",
                        "id": fila.get(campo_id),
                        "fecha": fila.get(campo_fecha),
                        "titulo": titulo,
                        "detalle": detalle,
                        "estado": fila.get("estado") or "Sin estado",
                        "sucursal": f"{origen} → {destino}",
                    })

        resultados.sort(key=lambda item: item.get("fecha") or "", reverse=True)
        pagina = resultados[offset:offset + limit]
        return {
            "items": pagina,
            "offset": offset,
            "limit": limit,
            "has_more": len(resultados) > offset + limit,
        }
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 500)


# --- NOTIFICACIONES INTERNAS ---
@app.get("/api/notificaciones/configuracion")
def configuracion_notificaciones(response: Response, usuario_actual: dict = Depends(obtener_usuario_actual)):
    response.headers["Cache-Control"] = "no-store"
    return _configuracion_notificaciones()


def _configuracion_notificaciones():
    valor = os.getenv("SGI_NOTIFICACIONES_ENABLED", "false").strip().lower()
    if valor not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de notificaciones inválida.")
    if valor == "false":
        return {"habilitado": False, "captura": False}
    try:
        filas = db.client.table("notificaciones_configuracion").select("capturar").eq("id", 1).execute().data
    except (APIError, httpx.HTTPError) as error:
        logging.getLogger(__name__).error("No se pudo consultar la configuración de notificaciones: %s", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo consultar la configuración de notificaciones.") from error
    if not isinstance(filas, list) or len(filas) != 1 or not isinstance(filas[0], dict) or not isinstance(filas[0].get("capturar"), bool):
        raise HTTPException(status_code=503, detail="Configuración de notificaciones no disponible.")
    return {"habilitado": True, "captura": filas[0]["capturar"]}


def _requerir_notificaciones():
    if not _configuracion_notificaciones()["habilitado"]:
        raise HTTPException(status_code=503, detail="Las notificaciones están deshabilitadas.")


def _error_notificacion(error: APIError):
    if error.code == "P0002":
        raise HTTPException(status_code=404, detail="Notificación no encontrada.") from error
    if error.code == "42501":
        raise HTTPException(status_code=403, detail="No tienes acceso a esta operación.") from error
    logging.getLogger(__name__).error("Error de base al procesar notificaciones (%s).", error.code)
    raise HTTPException(status_code=503, detail="No se pudieron procesar las notificaciones.") from error


@app.get("/api/notificaciones")
def listar_notificaciones(
    response: Response,
    offset: int = Query(default=0, ge=0, le=2147483647),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    response.headers["Cache-Control"] = "no-store"
    _requerir_notificaciones()
    try:
        datos = db.client.rpc("listar_notificaciones_internas", {
            "p_usuario": usuario_actual["id_usuario"], "p_offset": offset, "p_limit": limit,
        }).execute().data
    except APIError as error:
        _error_notificacion(error)
    except httpx.HTTPError as error:
        logging.getLogger(__name__).error("Error de comunicación al listar notificaciones: %s", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudieron cargar las notificaciones.") from error
    if not isinstance(datos, dict) or not isinstance(datos.get("items"), list) or not isinstance(datos.get("has_more"), bool):
        raise HTTPException(status_code=503, detail="Respuesta de notificaciones inválida.")
    return datos


@app.put("/api/notificaciones/{id_notificacion}/leida")
def marcar_notificacion_leida(id_notificacion: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    if not 0 < id_notificacion <= 9223372036854775807:
        raise HTTPException(status_code=422, detail="Notificación inválida.")
    _requerir_notificaciones()
    try:
        datos = db.client.rpc("marcar_notificacion_interna_leida", {
            "p_usuario": usuario_actual["id_usuario"], "p_notificacion": id_notificacion,
        }).execute().data
    except APIError as error:
        _error_notificacion(error)
    except httpx.HTTPError as error:
        logging.getLogger(__name__).error("Error de comunicación al marcar notificación: %s", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo marcar la notificación.") from error
    if not isinstance(datos, dict) or datos.get("status") != "success":
        raise HTTPException(status_code=503, detail="No se pudo confirmar la lectura.")
    return datos


# --- ENDPOINTS DEL MODULO: FACTURAS ---
@app.get("/api/configuracion/facturas-completas")
def configuracion_facturas_completas(usuario_actual: dict = Depends(obtener_usuario_actual)):
    habilitado = os.getenv("SGI_FACTURAS_COMPLETAS_ENABLED", "false").strip().lower()
    if habilitado not in ("true", "false"):
        raise HTTPException(status_code=503, detail="Configuración de facturas inválida.")
    return {"habilitado": habilitado == "true"}


@app.get("/api/configuracion/correcciones-facturas")
def configuracion_correcciones_facturas(usuario_actual: dict = Depends(obtener_usuario_actual)):
    valores = []
    for nombre in ("SGI_CORRECCIONES_FACTURAS_SCHEMA_READY", "SGI_CORRECCIONES_FACTURAS_ENABLED"):
        valor = os.getenv(nombre, "false").strip().lower()
        if valor not in ("true", "false"):
            raise HTTPException(status_code=503, detail="Configuración de correcciones inválida.")
        valores.append(valor == "true")
    if valores[1] and not valores[0]:
        raise HTTPException(status_code=503, detail="El esquema de correcciones no está habilitado.")
    return {"esquema_disponible": valores[0], "habilitado": valores[1]}


def _requerir_correcciones_habilitadas(usuario: dict):
    if not configuracion_correcciones_facturas(usuario)["habilitado"]:
        raise HTTPException(status_code=503, detail="Las correcciones de facturas están deshabilitadas.")


def _manejar_error_correccion(error: APIError):
    if error.code == "P0002":
        raise HTTPException(status_code=404, detail=error.message) from error
    if error.code == "P0001":
        raise HTTPException(status_code=409, detail=error.message) from error
    if error.code == "42501":
        raise HTTPException(status_code=403, detail="No tienes acceso a esta operación.") from error
    logging.getLogger(__name__).error("Error de base al procesar corrección (%s).", error.code)
    raise HTTPException(status_code=503, detail="No se pudo confirmar la operación. Reintenta con los mismos datos.") from error


def _huella_correccion(datos: dict) -> str:
    return hashlib.sha256(json.dumps(datos, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")).hexdigest()


def _solicitar_correccion_factura(data: CorreccionFacturaRequest, usuario: dict, clave: str):
    motivo = data.motivo.strip()
    if not motivo:
        raise HTTPException(status_code=422, detail="Indica el motivo de la corrección.")
    cambios = data.model_dump(exclude_none=True, include={"correlativo_factura", "rut_proveedor", "nombre_proveedor"})
    try:
        if "rut_proveedor" in cambios:
            cambios["rut_proveedor"] = normalizar_rut(cambios["rut_proveedor"])
        if "nombre_proveedor" in cambios:
            cambios["nombre_proveedor"] = cambios["nombre_proveedor"].strip()
            if not cambios["nombre_proveedor"]:
                raise ValueError("El nombre del proveedor no puede estar vacío.")
        archivo = validar_comprobante(data.comprobante_base64) if data.comprobante_base64 is not None else None
    except ValueError as error:
        raise HTTPException(status_code=422, detail=str(error)) from error
    if archivo:
        ruta = f"{usuario['id_usuario']}/{clave}/{archivo.huella}.{archivo.extension}"
        cambios.update(comprobante_path=ruta, comprobante_tipo=archivo.tipo, comprobante_sha256=archivo.huella)
    if not cambios:
        raise HTTPException(status_code=422, detail="Selecciona al menos un dato para corregir.")
    datos = {"id_factura": data.id_factura, "version_correccion": data.version_correccion,
             "motivo": motivo, "cambios": cambios}
    huella = _huella_correccion(datos)
    try:
        filas = db.client.table("factura_ingreso").select("id_sucursal").eq("id_factura", data.id_factura).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida al consultar factura.")
        if not filas:
            raise HTTPException(status_code=404, detail="Factura no encontrada.")
        if usuario["id_suc"] != filas[0]["id_sucursal"]:
            raise HTTPException(status_code=403, detail="Solo puedes solicitar correcciones de tu sucursal.")
        if archivo:
            reserva = db.client.rpc("reservar_comprobante_factura", {
                "p_clave": clave, "p_usuario": usuario["id_usuario"], "p_sucursal": filas[0]["id_sucursal"],
                "p_hash": huella, "p_path": ruta,
            }).execute().data
            if not isinstance(reserva, dict) or reserva.get("status") not in ("success", "conflict"):
                raise RuntimeError("Respuesta inválida al reservar comprobante.")
            if reserva["status"] == "conflict":
                raise HTTPException(status_code=409, detail="La clave ya fue utilizada para otra operación.")
            db.client.storage.from_(FACTURA_STORAGE_BUCKET).upload(
                ruta, archivo.contenido, {"content-type": archivo.tipo, "upsert": "true"}
            )
        resultado = _rpc_operativa("solicitar_correccion_factura", {
            "p_clave": clave, "p_hash": huella, "p_usuario": usuario["id_usuario"],
            "p_factura": data.id_factura, "p_version": data.version_correccion,
            "p_motivo": motivo, "p_cambios": cambios,
        }, "correccion_factura").data
        if isinstance(resultado, dict) and resultado.get("status") == "conflict":
            raise HTTPException(status_code=409, detail="La clave ya fue utilizada para otra operación.")
        if not isinstance(resultado, dict) or resultado.get("status") != "success" or not resultado.get("id_correccion"):
            raise RuntimeError("Respuesta inválida al solicitar corrección.")
        return resultado
    except HTTPException:
        raise
    except APIError as error:
        _manejar_error_correccion(error)
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo confirmar corrección (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo confirmar la corrección. Reintenta con los mismos datos.") from error


@app.post("/api/sucursal/correcciones-facturas")
async def solicitar_correccion_factura(
    request: Request,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    _requerir_correcciones_habilitadas(usuario_actual)
    partes = bytearray()
    async for parte in request.stream():
        if len(partes) + len(parte) > MAX_COMPROBANTE_BASE64 + 200_000:
            raise HTTPException(status_code=413, detail="La solicitud supera el tamaño permitido.")
        partes.extend(parte)
    try:
        data = CorreccionFacturaRequest.model_validate_json(partes)
    except ValidationError:
        raise HTTPException(status_code=422, detail="Los datos de la corrección no son válidos.")
    return await run_in_threadpool(_solicitar_correccion_factura, data, usuario_actual, idempotency_key)


@app.post("/api/superadmin/correcciones-facturas/{id_correccion}/resolver")
def resolver_correccion_factura(
    id_correccion: int, data: ResolverCorreccionFacturaRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    _requerir_correcciones_habilitadas(usuario_actual)
    observacion = data.observacion.strip()
    if id_correccion <= 0 or not observacion:
        raise HTTPException(status_code=422, detail="Indica una resolución y observación válidas.")
    datos = {"id_correccion": id_correccion, "estado": data.estado, "observacion": observacion}
    try:
        resultado = _rpc_operativa("resolver_correccion_factura", {
            "p_clave": idempotency_key, "p_hash": _huella_correccion(datos),
            "p_usuario": usuario_actual["id_usuario"], "p_id": id_correccion,
            "p_estado": data.estado, "p_observacion": observacion,
        }, "correccion_factura").data
        if isinstance(resultado, dict) and resultado.get("status") == "conflict":
            raise HTTPException(status_code=409, detail="La clave ya fue utilizada para otra operación.")
        if not isinstance(resultado, dict) or resultado.get("status") != "success":
            raise RuntimeError("Respuesta inválida al resolver corrección.")
        return resultado
    except HTTPException:
        raise
    except APIError as error:
        _manejar_error_correccion(error)
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo confirmar resolución de corrección (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo confirmar la resolución. Reintenta con los mismos datos.") from error


def _listar_correcciones(id_sucursal: Optional[int], offset: int, limit: int):
    consulta = db.client.table("correccion_factura").select(
        "id,id_factura,id_sucursal,id_usuario,fecha,motivo,anterior,propuesto,"
        "correccion_factura_resolucion(estado,observacion,id_usuario,fecha)"
    )
    if id_sucursal is not None:
        consulta = consulta.eq("id_sucursal", id_sucursal)
    filas = consulta.order("id", desc=True).range(offset, offset + limit).execute().data
    if not isinstance(filas, list):
        raise RuntimeError("Respuesta inválida de correcciones.")
    items = []
    for fila in filas[:limit]:
        anterior, propuesto = fila["anterior"], fila["propuesto"]
        resolucion = fila.get("correccion_factura_resolucion")
        if isinstance(resolucion, list):
            resolucion = resolucion[0] if resolucion else None
        campos = ("correlativo_factura", "rut_proveedor", "nombre_proveedor")
        items.append({
            "id": fila["id"], "id_factura": fila["id_factura"], "id_sucursal": fila["id_sucursal"],
            "id_usuario": fila["id_usuario"], "fecha": fila["fecha"], "motivo": fila["motivo"],
            "anterior": {campo: anterior.get(campo) for campo in campos},
            "propuesto": {campo: propuesto.get(campo) for campo in campos},
            "comprobante_nuevo": bool(propuesto.get("comprobante_path")
                                      and propuesto.get("comprobante_path") != anterior.get("comprobante_path")),
            "resolucion": resolucion,
        })
    return {"items": items, "offset": offset, "limit": limit, "has_more": len(filas) > limit}


@app.get("/api/sucursal/{id_sucursal}/correcciones-facturas")
def listar_correcciones_sucursal(
    id_sucursal: int, offset: int = Query(default=0, ge=0), limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    if not configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]:
        return {"disponible": False}
    try:
        return {"disponible": True, **_listar_correcciones(id_sucursal, offset, limit)}
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/superadmin/correcciones-facturas")
def listar_correcciones_admin(
    offset: int = Query(default=0, ge=0), limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if not configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]:
        return {"disponible": False}
    try:
        return {"disponible": True, **_listar_correcciones(None, offset, limit)}
    except Exception as error:
        manejar_error(error, 500)


def _descargar_comprobante(path: str, tipo: str, sha: str, nombre: str):
    contenido = db.client.storage.from_(FACTURA_STORAGE_BUCKET).download(path)
    if not isinstance(contenido, bytes) or hashlib.sha256(contenido).hexdigest() != sha:
        raise RuntimeError("El comprobante no coincide con su huella.")
    return Response(content=contenido, media_type=tipo, headers={
        "Content-Disposition": f'attachment; filename="{nombre}"',
        "X-Content-Type-Options": "nosniff", "Cache-Control": "no-store",
    })


@app.get("/api/sucursal/correcciones-facturas/{id_correccion}/comprobante")
def descargar_comprobante_correccion(id_correccion: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    if not configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]:
        raise HTTPException(status_code=503, detail="Las correcciones no están disponibles.")
    if id_correccion <= 0:
        raise HTTPException(status_code=422, detail="Corrección inválida.")
    try:
        filas = db.client.table("correccion_factura").select("id_sucursal,anterior,propuesto")\
            .eq("id", id_correccion).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de corrección.")
        if not filas:
            raise HTTPException(status_code=404, detail="Corrección no encontrada.")
        fila = filas[0]
        verificar_acceso_sucursal(usuario_actual, fila["id_sucursal"])
        anterior, propuesto = fila["anterior"], fila["propuesto"]
        path = propuesto.get("comprobante_path")
        if not path or path == anterior.get("comprobante_path"):
            raise HTTPException(status_code=404, detail="La corrección no propone un comprobante nuevo.")
        return _descargar_comprobante(path, propuesto["comprobante_tipo"], propuesto["comprobante_sha256"],
                                       f"correccion-{id_correccion}")
    except HTTPException:
        raise
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo descargar comprobante de corrección (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo verificar o descargar el comprobante.") from error


@app.get("/api/superadmin/comprobantes-pendientes")
def comprobantes_pendientes(
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=20, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if (not configuracion_facturas_completas(usuario_actual)["habilitado"]
            and not configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]):
        return {"disponible": False}
    try:
        filas = db.client.table("factura_comprobante_intento").select(
            "clave,id_sucursal,fecha_creacion"
        ).eq("estado", "RESERVADO").order("fecha_creacion", desc=True).order("clave", desc=True).range(offset, offset + limit).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de comprobantes pendientes.")
        return {"disponible": True, "items": filas[:limit], "offset": offset, "limit": limit,
                "has_more": len(filas) > limit}
    except Exception as error:
        logging.getLogger(__name__).error("No se pudieron consultar comprobantes pendientes (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudieron consultar comprobantes pendientes.") from error


def _registrar_factura_completa(data: FacturaCompletaRequest, usuario: dict, clave: str):
    verificar_acceso_sucursal(usuario, data.id_sucursal)
    try:
        rut = normalizar_rut(data.rut_proveedor)
        archivo = validar_comprobante(data.comprobante_base64)
    except ValueError as error:
        raise HTTPException(status_code=422, detail=str(error)) from error
    nombre = data.nombre_proveedor.strip()
    if not nombre or any(not item.talla.strip() for item in data.items):
        raise HTTPException(status_code=422, detail="El proveedor y las tallas no pueden estar vacíos.")
    if sum(item.cantidad * item.precio_unitario for item in data.items) > 9007199254740991:
        raise HTTPException(status_code=422, detail="El total de prendas excede el máximo permitido.")
    ruta = f"{usuario['id_usuario']}/{clave}/{archivo.huella}.{archivo.extension}"
    datos = {
        "correlativo_factura": data.correlativo_factura, "rut_proveedor": rut,
        "nombre_proveedor": nombre, "id_sucursal": data.id_sucursal,
        "fecha_emision": data.fecha_emision.isoformat(), "total_impreso": data.total_impreso,
        "items": [item.model_dump() for item in data.items],
        "comprobante_path": ruta, "comprobante_tipo": archivo.tipo, "comprobante_sha256": archivo.huella,
    }
    huella = hashlib.sha256(json.dumps(datos, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")).hexdigest()
    try:
        reserva = db.client.rpc("reservar_comprobante_factura", {
            "p_clave": clave, "p_usuario": usuario["id_usuario"], "p_sucursal": data.id_sucursal,
            "p_hash": huella, "p_path": ruta,
        }).execute().data
        if not isinstance(reserva, dict):
            raise RuntimeError("Respuesta inválida al reservar comprobante.")
        if reserva.get("status") == "conflict":
            raise HTTPException(status_code=409, detail="La clave ya fue utilizada para otra factura.")
        if reserva.get("status") != "success":
            raise RuntimeError("No se pudo reservar el comprobante.")
        db.client.storage.from_(FACTURA_STORAGE_BUCKET).upload(
            ruta, archivo.contenido, {"content-type": archivo.tipo, "upsert": "true"}
        )
        resultado = _rpc_operativa("registrar_factura_completa_idempotente", {
            "p_clave": clave, "p_usuario": usuario["id_usuario"], "p_hash": huella, "p_datos": datos,
        }, "factura").data
        if isinstance(resultado, dict) and resultado.get("_idempotency_conflict"):
            raise HTTPException(status_code=409, detail="La clave ya fue utilizada para otra operación.")
        if not isinstance(resultado, dict) or resultado.get("status") != "success" or not resultado.get("id_factura"):
            raise RuntimeError("Respuesta inválida al registrar factura.")
        return {"status": "success", "id_factura": resultado["id_factura"]}
    except HTTPException:
        raise
    except APIError as error:
        logging.getLogger(__name__).warning("No se pudo registrar la factura completa; código de base: %s.", error.code)
        if error.code == "P0001":
            raise HTTPException(status_code=400, detail=error.message or "No se pudo registrar la factura.") from error
        raise HTTPException(status_code=503, detail="No se pudo confirmar la factura. Reintenta con los mismos datos.") from error
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo confirmar la factura completa (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo confirmar la factura. Reintenta con los mismos datos.") from error


@app.post("/api/sucursal/facturas-completas")
async def ingresar_factura_completa(
    request: Request,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    if not configuracion_facturas_completas(usuario_actual)["habilitado"]:
        raise HTTPException(status_code=503, detail="El ingreso de facturas completas está deshabilitado.")
    partes = bytearray()
    async for parte in request.stream():
        if len(partes) + len(parte) > MAX_COMPROBANTE_BASE64 + 200_000:
            raise HTTPException(status_code=413, detail="La solicitud supera el tamaño permitido.")
        partes.extend(parte)
    try:
        data = FacturaCompletaRequest.model_validate_json(partes)
    except ValidationError:
        raise HTTPException(status_code=422, detail="Los datos de la factura o el comprobante no son válidos.")
    return await run_in_threadpool(_registrar_factura_completa, data, usuario_actual, idempotency_key)


@app.get("/api/sucursal/facturas/{id_factura}/comprobante")
def descargar_comprobante_factura(id_factura: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    if id_factura <= 0:
        raise HTTPException(status_code=422, detail="Factura inválida.")
    try:
        tabla = ("factura_datos_vigentes" if configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]
                 else "factura_ingreso")
        filas = db.client.table(tabla).select(
            "id_sucursal,comprobante_path,comprobante_tipo,comprobante_sha256"
        ).eq("id_factura", id_factura).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de factura.")
        if not filas:
            raise HTTPException(status_code=404, detail="Factura no encontrada.")
        factura = filas[0]
        verificar_acceso_sucursal(usuario_actual, factura["id_sucursal"])
        if not factura["comprobante_path"]:
            raise HTTPException(status_code=404, detail="La factura no tiene comprobante.")
        return _descargar_comprobante(factura["comprobante_path"], factura["comprobante_tipo"],
                                      factura["comprobante_sha256"], f"factura-{id_factura}")
    except HTTPException:
        raise
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo descargar un comprobante (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo verificar o descargar el comprobante.") from error


@app.get("/api/sucursal/facturas/{id_factura}/comprobante-original")
def descargar_comprobante_original(id_factura: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    if not configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"]:
        raise HTTPException(status_code=503, detail="Las correcciones no están disponibles.")
    if id_factura <= 0:
        raise HTTPException(status_code=422, detail="Factura inválida.")
    try:
        filas = db.client.table("factura_ingreso").select(
            "id_sucursal,comprobante_path,comprobante_tipo,comprobante_sha256"
        ).eq("id_factura", id_factura).execute().data
        if not isinstance(filas, list):
            raise RuntimeError("Respuesta inválida de factura.")
        if not filas:
            raise HTTPException(status_code=404, detail="Factura no encontrada.")
        factura = filas[0]
        verificar_acceso_sucursal(usuario_actual, factura["id_sucursal"])
        if not factura["comprobante_path"]:
            raise HTTPException(status_code=404, detail="La factura original no tiene comprobante.")
        return _descargar_comprobante(factura["comprobante_path"], factura["comprobante_tipo"],
                                      factura["comprobante_sha256"], f"factura-original-{id_factura}")
    except HTTPException:
        raise
    except Exception as error:
        logging.getLogger(__name__).error("No se pudo descargar el comprobante original (%s).", type(error).__name__)
        raise HTTPException(status_code=503, detail="No se pudo verificar o descargar el comprobante.") from error


@app.get("/api/sucursal/facturas-historial/{id_sucursal}")
def obtener_historial_facturas(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("factura_ingreso")\
            .select("*, detalle_factura(*, producto_catalogo(*))")\
            .eq("id_sucursal", id_sucursal)\
            .order("fecha_ingreso", desc=True)\
            .execute()
        if configuracion_correcciones_facturas(usuario_actual)["esquema_disponible"] and res.data:
            ids = [factura["id_factura"] for factura in res.data]
            vigentes = {}
            for inicio in range(0, len(ids), 100):
                filas = db.client.table("factura_datos_vigentes").select(
                    "id_factura,correlativo_factura,rut_proveedor,nombre_proveedor,comprobante_path,"
                    "comprobante_tipo,comprobante_sha256,version_correccion"
                ).in_("id_factura", ids[inicio:inicio + 100]).execute().data
                if not isinstance(filas, list):
                    raise RuntimeError("Respuesta inválida de facturas vigentes.")
                vigentes.update({fila["id_factura"]: fila for fila in filas})
            for factura in res.data:
                actual = vigentes.get(factura["id_factura"])
                if not actual:
                    raise RuntimeError("No se encontraron datos vigentes de la factura.")
                factura["datos_originales"] = {
                    campo: factura.get(campo) for campo in ("correlativo_factura", "rut_proveedor", "nombre_proveedor")
                }
                factura["comprobante_original_distinto"] = bool(
                    factura.get("comprobante_path") and factura.get("comprobante_path") != actual["comprobante_path"]
                )
                factura.update(actual)
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.post("/api/sucursal/facturas")
def ingresar_factura(
    data: FacturaCreateRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    if configuracion_facturas_completas(usuario_actual)["habilitado"]:
        raise HTTPException(status_code=410, detail="Utiliza el formulario de factura completa.")
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal)
    try:
        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "factura", {
            "p_correlativo_factura": data.correlativo_factura,
            "p_rut_proveedor": data.rut_proveedor,
            "p_nombre_proveedor": data.nombre_proveedor,
            "p_id_sucursal": data.id_sucursal,
            "p_id_usuario_registra": usuario_actual["id_usuario"],
            "p_items": [item.model_dump() for item in data.items]
        })

        if result.get("status") != "success":
            raise RuntimeError("La función de ingreso de factura devolvió una respuesta inesperada.")

        return {"status": "success", "message": "Factura e inventario procesados correctamente."}
    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=400, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)


# --- ENDPOINTS DEL MODULO: ENTREGAS MASIVAS ---
@app.post("/api/sucursal/entregas-masivas")
def registrar_entrega_masiva(
    data: EntregaMasivaRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal)
    try:
        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "entrega", {
            "p_id_colaborador": data.id_colaborador,
            "p_items": [item.model_dump() for item in data.items],
            "p_id_usuario_despacha": usuario_actual["id_usuario"],
            "p_id_sucursal": data.id_sucursal,
            "p_motivo": data.motivo.strip() if data.motivo and data.motivo.strip() else None,
        })

        if result.get("status") != "success":
            raise RuntimeError("La función de entrega atómica devolvió una respuesta inesperada.")

        return {"status": "success", "message": "Entrega masiva procesada exitosamente."}

    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=400, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)


# --- ENDPOINTS DEL MODULO: SOLICITUDES DE ANULACIÓN ---
@app.post("/api/sucursal/solicitar-anulacion")
def solicitar_anulacion_factura(
    data: SolicitudAnulacionRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    try:
        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "solicitud_anulacion", {
            "p_id_factura": data.id_factura,
            "p_id_usuario_solicita": usuario_actual["id_usuario"],
            "p_motivo": data.motivo,
        })
        if result.get("status") != "success":
            raise RuntimeError("La función de solicitud de anulación devolvió una respuesta inesperada.")
        return {
            "status": "success",
            "message": "Solicitud enviada a la cola.",
            "id_solicitud": result.get("id_solicitud"),
        }
    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0002":
            raise HTTPException(status_code=404, detail=e.message or "La factura especificada no existe.") from e
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=409, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)

@app.get("/api/sucursal/{id_sucursal}/solicitudes-anulacion")
def obtener_historial_solicitudes_sucursal(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("anulacion_factura_solicitud")\
            .select("*, factura_ingreso(correlativo_factura)")\
            .eq("id_sucursal", id_sucursal)\
            .order("fecha_solicitud", desc=True)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)


# --- ENDPOINTS DEL MODULO: STOCK OUT (ENTREGAS / MERMAS) ---
@app.post("/api/sucursal/stock-out/{id_sucursal}")
def procesar_stock_out(
    id_sucursal: int,
    data: StockOutRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "salida", {
            "p_origen": data.origen,
            "p_id_colaborador": data.id_colaborador,
            "p_id_usuario": usuario_actual["id_usuario"],
            "p_id_producto": data.id_producto,
            "p_talla": data.talla,
            "p_cantidad": data.cantidad,
            "p_id_sucursal": id_sucursal,
            "p_tipo_salida": data.tipo_salida,
        })

        if result.get("status") != "success":
            raise RuntimeError("La función de salida de stock devolvió una respuesta inesperada.")

        return {"status": "success", "message": "Transacción Stock Out registrada."}
    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=400, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)


@app.get("/api/sucursal/salidas-historial/{id_sucursal}")
def obtener_historial_salidas_sucursal(
    id_sucursal: int,
    offset: int = Query(default=0, ge=0),
    limit: int = Query(default=50, ge=1, le=100),
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("salida_stock")\
            .select(
                "id_salida, fecha_salida, id_usuario, tipo_salida, motivo, "
                "id_colaborador, id_producto, talla, cantidad, "
                "actor:sucursal_usuaria!salida_stock_id_usuario_fkey(correo_usuario_suc), "
                "colaborador:colaborador!salida_stock_id_colaborador_fkey(nombre,apellido), "
                "producto:producto_catalogo!salida_stock_id_producto_fkey(nombre_item)"
            )\
            .eq("id_sucursal_origen", id_sucursal)\
            .order("fecha_salida", desc=True)\
            .range(offset, offset + limit)\
            .execute()
        movimientos = res.data
        return {
            "items": movimientos[:limit],
            "offset": offset,
            "limit": limit,
            "has_more": len(movimientos) > limit,
        }
    except Exception as e:
        manejar_error(e, 500)


@app.get("/api/sucursal/entregas-historial/{id_sucursal}")
def obtener_historial_entregas_sucursal(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("entrega_insumo")\
            .select("*, colaborador(*), detalle_entrega(*, producto_catalogo(*))")\
            .eq("id_sucursal", id_sucursal)\
            .order("fecha_entrega", desc=True)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)


@app.post("/api/sucursal/comprobantes-entrega")
def descargar_comprobantes_entrega(
    data: ComprobantesEntregaRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal)
    try:
        res = db.client.table("entrega_insumo").select(
            "id_entrega,id_sucursal,fecha_entrega,motivo,"
            "colaborador(rut,nombre,apellido),"
            "sucursal:sucursal_usuaria!entrega_insumo_id_sucursal_fkey(nombre_suc),"
            "detalle_entrega(cantidad,talla,producto_catalogo(nombre_item))"
        ).eq("id_sucursal", data.id_sucursal).in_("id_entrega", data.id_entregas).execute()
        por_id = {entrega["id_entrega"]: entrega for entrega in res.data}
        if (set(por_id) != set(data.id_entregas)
                or any(entrega.get("id_sucursal") != data.id_sucursal for entrega in res.data)):
            raise HTTPException(status_code=404, detail="No se encontraron todas las entregas en esta sucursal.")

        comprobantes = []
        for id_entrega in data.id_entregas:
            entrega = por_id[id_entrega]
            colaborador = entrega.get("colaborador") or {}
            sucursal = entrega.get("sucursal") or {}
            detalles = entrega.get("detalle_entrega") or []
            try:
                fecha = datetime.fromisoformat(entrega["fecha_entrega"].replace("Z", "+00:00"))
            except (KeyError, AttributeError, TypeError, ValueError) as error:
                raise HTTPException(
                    status_code=409, detail=f"La entrega {id_entrega} no tiene una fecha válida."
                ) from error
            comprobantes.append(ComprobanteEntrega(
                id_entrega=id_entrega,
                fecha=fecha,
                sucursal=sucursal.get("nombre_suc"),
                trabajador=" ".join(
                    valor.strip() for valor in (colaborador.get("nombre"), colaborador.get("apellido"))
                    if isinstance(valor, str) and valor.strip()
                ),
                rut=colaborador.get("rut"),
                motivo=entrega.get("motivo"),
                detalles=[
                    DetallePrenda(
                        nombre=(detalle.get("producto_catalogo") or {}).get("nombre_item"),
                        talla=detalle.get("talla"),
                        cantidad=detalle.get("cantidad"),
                    )
                    for detalle in detalles
                ],
            ))
        try:
            contenido = crear_comprobantes_entrega_pdf(comprobantes)
        except ValueError as error:
            raise HTTPException(status_code=409, detail=str(error)) from error
        return Response(
            content=contenido,
            media_type="application/pdf",
            headers={
                "Content-Disposition": 'attachment; filename="comprobantes-entrega.pdf"',
                "Cache-Control": "no-store",
            },
        )
    except HTTPException:
        raise
    except Exception as error:
        manejar_error(error, 500)


# --- ENDPOINTS EXCLUSIVOS DEL MODULO: SUPERADMIN ---
@app.get("/api/superadmin/sucursales")
def superadmin_listar_sucursales(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("sucursal_usuaria").select("*").execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.post("/api/superadmin/sucursales")
def superadmin_crear_sucursal(data: SucursalCreate, usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    validar_password_segura(data.password)
    try:
        user_auth = db.client.auth.admin.create_user({
            "email": data.correo_usuario_suc,
            "password": data.password,
            "email_confirm": True
        })

        if not user_auth.user:
            raise HTTPException(status_code=400, detail="No se pudo registrar en Auth Server.")

        res = db.client.table("sucursal_usuaria").insert({
            "nombre_suc": data.nombre_suc,
            "correo_usuario_suc": data.correo_usuario_suc,
            "id_usuario": user_auth.user.id,
            "rol": "usuario",
            "estado": True
        }).execute()

        return {"status": "success", "data": res.data}
    except Exception as e:
        manejar_error(e, 400)

@app.put("/api/superadmin/sucursales/{id_suc}/estado")
def superadmin_actualizar_estado_sucursal(id_suc: int, data: SucursalEstadoUpdate, usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("sucursal_usuaria")\
            .update({"estado": data.estado})\
            .eq("id_suc", id_suc)\
            .execute()
        return {"status": "success", "data": res.data}
    except Exception as e:
        manejar_error(e, 400)

@app.put("/api/superadmin/sucursales/{id_suc}/perfil")
def superadmin_actualizar_perfil_sucursal(id_suc: int, data: SucursalPerfilUpdate, usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    if data.password:
        validar_password_segura(data.password)
    try:
        id_usuario_final = data.id_usuario
        cuenta_recien_creada = False

        if data.id_usuario:
            # Ya tiene cuenta de Auth: actualizar email/clave SOLO si realmente cambiaron
            fila_actual = db.client.table("sucursal_usuaria").select("correo_usuario_suc").eq("id_suc", id_suc).execute()
            correo_actual = fila_actual.data[0]["correo_usuario_suc"] if fila_actual.data else None

            auth_update = {}
            if data.correo_usuario_suc and data.correo_usuario_suc != correo_actual:
                auth_update["email"] = data.correo_usuario_suc
            if data.password:
                auth_update["password"] = data.password

            if auth_update:
                db.client.auth.admin.update_user_by_id(data.id_usuario, auth_update)
        else:
            # Esta sede nunca tuvo cuenta de Auth creada (ej. carga masiva antigua)
            if not data.password:
                raise HTTPException(
                    status_code=400,
                    detail="Esta sede no tiene cuenta de acceso creada todavía. Escribe una contraseña para crearla."
                )
            user_auth = db.client.auth.admin.create_user({
                "email": data.correo_usuario_suc,
                "password": data.password,
                "email_confirm": True
            })
            if not user_auth.user:
                raise HTTPException(status_code=400, detail="No se pudo crear la cuenta en Auth.")
            id_usuario_final = user_auth.user.id
            cuenta_recien_creada = True

        update_payload = {
            "nombre_suc": data.nombre_suc,
            "correo_usuario_suc": data.correo_usuario_suc,
            "id_usuario": id_usuario_final
        }
        if cuenta_recien_creada:
            update_payload["estado"] = True

        res = db.client.table("sucursal_usuaria")\
            .update(update_payload)\
            .eq("id_suc", id_suc)\
            .execute()
        return {"status": "success", "data": res.data}
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.delete("/api/superadmin/sucursales/{id_suc}")
def superadmin_eliminar_sucursal(id_suc: int, id_usuario: Optional[str] = None, usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)

    # Orden deliberado: primero la cuenta de Auth. Si falla, no se toca la fila
    # (la sede queda intacta, se puede reintentar sin haber perdido nada).
    if id_usuario:
        try:
            db.client.auth.admin.delete_user(id_usuario)
        except Exception as e:
            manejar_error(e, 400)

    try:
        db.client.table("sucursal_usuaria").delete().eq("id_suc", id_suc).execute()
    except Exception as e:
        # La cuenta de Auth ya se borró pero la fila no: no lo escondemos,
        # se registra y se avisa explícitamente en vez de dejarlo inconsistente en silencio.
        registrar_evento_seguridad(
            "INCONSISTENCIA_DATOS",
            f"Se eliminó la cuenta Auth {id_usuario} pero falló borrar sucursal_usuaria id_suc={id_suc}: {type(e).__name__}: {e}"
        )
        raise HTTPException(
            status_code=500,
            detail="Se eliminó la cuenta de acceso pero no se pudo eliminar el registro de la sede. Contacta a soporte técnico."
        )

    return {"status": "success"}

@app.get("/api/superadmin/anulaciones-solicitudes")
def superadmin_listar_solicitudes(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("anulacion_factura_solicitud")\
            .select("*, sucursal_usuaria!id_sucursal(nombre_suc)")\
            .order("fecha_solicitud", desc=True)\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.get("/api/superadmin/facturas/{id_factura}/auditoria")
def superadmin_obtener_auditoria_factura(
    id_factura: int,
    usuario_actual: dict = Depends(obtener_usuario_actual),
):
    requerir_admin(usuario_actual)
    if id_factura <= 0:
        raise HTTPException(status_code=400, detail="ID de factura inválido.")
    try:
        res = db.client.table("auditoria_factura").select("*")\
            .eq("id_factura", id_factura)\
            .order("fecha_evento").order("id_auditoria").execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.put("/api/superadmin/anulaciones-solicitudes/{id_solicitud}/resolver")
def superadmin_resolver_solicitud(
    id_solicitud: int,
    data: ResolucionAnulacionRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    if id_solicitud <= 0:
        raise HTTPException(status_code=400, detail="ID de solicitud inválido.")
    try:
        result = ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "resolver_anulacion", {
            "p_id_solicitud": id_solicitud,
            "p_estado": data.estado,
            "p_observacion_resolucion": data.observacion_resolucion,
            "p_id_usuario_resuelve": usuario_actual["id_usuario"],
        })
        if result.get("status") != "success":
            raise RuntimeError("La función de resolución de anulación devolvió una respuesta inesperada.")
        return {
            "status": "success",
            "message": f"Solicitud procesada como {data.estado}.",
            "warnings": result.get("warnings", []),
        }
    except HTTPException:
        raise
    except APIError as e:
        if e.code == "P0002":
            raise HTTPException(status_code=404, detail=e.message or "La solicitud no existe.") from e
        if e.code == "P0001" and e.message:
            raise HTTPException(status_code=409, detail=e.message) from e
        manejar_error(e, 400)
    except Exception as e:
        manejar_error(e, 400)
    
@app.get("/api/superadmin/stock-consolidado-global")
def obtener_stock_consolidado_global(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("inventario_stock")\
            .select("*, sucursal_usuaria(nombre_suc), producto_catalogo(*)")\
            .execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)


@app.get("/api/superadmin/resumen-stock-facturas")
def obtener_resumen_stock_facturas(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)

    def consultar_tabla(tabla, columnas, clave, *, estado=None):
        filas = []
        ultimo = None
        while True:
            consulta = db.client.table(tabla).select(columnas)
            if estado is not None:
                consulta = consulta.eq("estado", estado)
            if ultimo is not None:
                consulta = consulta.gt(clave, ultimo)
            pagina = consulta.order(clave).limit(500).execute().data
            if not isinstance(pagina, list):
                raise ValueError("Respuesta inválida al consultar el resumen.")
            if not pagina:
                return filas
            for fila in pagina:
                identificador = fila[clave]
                if not isinstance(identificador, int) or (ultimo is not None and identificador <= ultimo):
                    raise ValueError("Paginación inválida al consultar el resumen.")
                ultimo = identificador
            filas.extend(pagina)

    try:
        stock = consultar_tabla(
            "inventario_stock",
            "id_stock,id_sucursal,id_producto,talla,cantidad_disponible,"
            "sucursal_usuaria(nombre_suc),producto_catalogo(precio_unitario::text)",
            "id_stock",
        )
        facturas = consultar_tabla(
            "factura_ingreso", "*,sucursal_usuaria!factura_ingreso_id_sucursal_fkey(nombre_suc)",
            "id_factura",
        )
        anulaciones = consultar_tabla(
            "anulacion_factura_solicitud", "id_solicitud,id_factura", "id_solicitud", estado="APROBADA",
        )
        return {
            "generado_en": datetime.now(timezone.utc).isoformat(),
            **resumir_stock_y_facturas(stock, facturas, anulaciones),
        }
    except Exception as error:
        manejar_error(error, 500)


@app.get("/api/superadmin/reporte-entregas-global")
async def get_reporte_entregas_global(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("entrega_insumo")\
            .select(
                "id_entrega, fecha_entrega, id_sucursal, "
                "sucursal_usuaria!entrega_insumo_id_sucursal_fkey(nombre_suc), "
                "colaborador(nombre, apellido, rut), "
                "detalle_entrega(cantidad, talla, producto_catalogo(nombre_item, precio_unitario))"
            )\
            .order("fecha_entrega", desc=True)\
            .execute()

        filas = []
        for entrega in res.data:
            suc = entrega.get("sucursal_usuaria") or {}
            colab = entrega.get("colaborador") or {}
            detalles = entrega.get("detalle_entrega") or []

            if not detalles:
                filas.append({
                    "id_entrega": entrega.get("id_entrega"),
                    "fecha_entrega": entrega.get("fecha_entrega"),
                    "id_sucursal": entrega.get("id_sucursal"),
                    "nombre_suc": suc.get("nombre_suc") or f"Sede #{entrega.get('id_sucursal')}",
                    "nombre_colaborador": f"{colab.get('nombre','')} {colab.get('apellido','')}".strip() or "—",
                    "rut_colaborador": colab.get("rut") or "—",
                    "nombre_item": "— sin detalle —",
                    "talla": "-",
                    "cantidad": 0,
                    "precio_unitario": 0,
                    "valor_total": 0
                })
                continue

            for item in detalles:
                prod = item.get("producto_catalogo") or {}
                cantidad = item.get("cantidad") or 0
                precio_unitario = float(prod.get("precio_unitario") or 0)
                filas.append({
                    "id_entrega": entrega.get("id_entrega"),
                    "fecha_entrega": entrega.get("fecha_entrega"),
                    "id_sucursal": entrega.get("id_sucursal"),
                    "nombre_suc": suc.get("nombre_suc") or f"Sede #{entrega.get('id_sucursal')}",
                    "nombre_colaborador": f"{colab.get('nombre','')} {colab.get('apellido','')}".strip() or "—",
                    "rut_colaborador": colab.get("rut") or "—",
                    "nombre_item": prod.get("nombre_item") or "—",
                    "talla": item.get("talla") or "-",
                    "cantidad": cantidad,
                    "precio_unitario": precio_unitario,
                    "valor_total": round(precio_unitario * cantidad, 2)
                })

        return filas
    except Exception as e:
        manejar_error(e, 500)


# --- ENDPOINTS DE TRANSFERENCIAS (LOCAL Y SUPERADMIN) ---

@app.post("/api/sucursal/solicitar-transferencia-stock")
def solicitar_transferencia_stock(
    data: SolicitudTransferenciaStock,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal_origen)
    try:
        return ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "transferencia_stock", {
            "p_id_sucursal_origen": data.id_sucursal_origen,
            "p_id_sucursal_destino": data.id_sucursal_destino,
            "p_id_producto": data.id_producto,
            "p_talla": data.talla,
            "p_cantidad": data.cantidad,
            "p_motivo": data.motivo,
            "p_id_usuario": usuario_actual["id_usuario"],
        })
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.post("/api/sucursal/solicitar-transferencia-colaborador")
def solicitar_transferencia_colaborador(
    data: SolicitudTransferenciaColab,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal_origen)
    try:
        return ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "transferencia_colaborador", {
            "p_id_colaborador": data.id_colaborador,
            "p_id_sucursal_origen": data.id_sucursal_origen,
            "p_id_sucursal_destino": data.id_sucursal_destino,
            "p_motivo": data.motivo,
            "p_id_usuario": usuario_actual["id_usuario"],
        })
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.get("/api/transferencias/historial/{id_sucursal}")
def obtener_historial_transferencias(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        req_stock = db.client.table("transferencia_stock_solicitud")\
            .select("*, producto_catalogo(*), sucursal_usuaria!id_sucursal_destino(nombre_suc)")\
            .eq("id_sucursal_origen", id_sucursal).order("fecha_solicitud", desc=True).execute()
        
        req_colab = db.client.table("transferencia_colaborador_solicitud")\
            .select("*, colaborador(*), sucursal_usuaria!id_sucursal_destino(nombre_suc)")\
            .eq("id_sucursal_origen", id_sucursal).order("fecha_solicitud", desc=True).execute()
            
        return {"stock": req_stock.data, "colaboradores": req_colab.data}
    except Exception as e:
        manejar_error(e, 500)

@app.get("/api/superadmin/transferencias-solicitudes")
def superadmin_listar_transferencias(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        req_stock = db.client.table("transferencia_stock_solicitud")\
            .select("*, producto_catalogo(*), origen:sucursal_usuaria!id_sucursal_origen(nombre_suc), destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)").order("fecha_solicitud", desc=True).execute()
        
        req_colab = db.client.table("transferencia_colaborador_solicitud")\
            .select("*, colaborador(*), origen:sucursal_usuaria!id_sucursal_origen(nombre_suc), destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)").order("fecha_solicitud", desc=True).execute()
        
        return {"stock": req_stock.data, "colaboradores": req_colab.data}
    except Exception as e:
        manejar_error(e, 500)

@app.put("/api/superadmin/transferencia/{tipo}/{id_solicitud}/resolver")
def superadmin_resolver_transferencia(
    tipo: str,
    id_solicitud: int,
    data: ResolucionTransferenciaRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    if tipo not in ("stock", "colaborador"):
        raise HTTPException(status_code=400, detail="Tipo de transferencia inválido.")
    try:
        return ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "resolver_transferencia", {
            "p_tipo": tipo,
            "p_id_solicitud": id_solicitud,
            "p_estado": data.estado,
            "p_observacion_resolucion": data.observacion_resolucion,
            "p_id_usuario": usuario_actual["id_usuario"],
        })
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)


# --- ENDPOINTS DE LOTES DE TRANSFERENCIA (DISTRIBUCIÓN SUPERADMIN A VARIOS CINES) ---

@app.post("/api/superadmin/lote-transferencia")
def crear_lote_transferencia(
    data: LoteTransferenciaCreate,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    requerir_admin(usuario_actual)
    try:
        if not data.items:
            raise HTTPException(status_code=400, detail="El lote debe tener al menos un ítem.")
        if not data.ids_sucursales_destino:
            raise HTTPException(status_code=400, detail="Debes seleccionar al menos un cine destino.")

        return ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "crear_lotes_transferencia", {
            "p_id_sucursal_origen": data.id_sucursal_origen,
            "p_ids_sucursales_destino": data.ids_sucursales_destino,
            "p_id_usuario_envia": usuario_actual["id_usuario"],
            "p_motivo": data.motivo,
            "p_items": [
                {"id_producto": item.id_producto, "talla": item.talla, "cantidad": item.cantidad}
                for item in data.items
            ],
        })
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)

@app.get("/api/superadmin/lotes-transferencia")
def superadmin_listar_lotes(usuario_actual: dict = Depends(obtener_usuario_actual)):
    requerir_admin(usuario_actual)
    try:
        res = db.client.table("transferencia_lote")\
            .select("*, transferencia_lote_detalle(*, producto_catalogo(*)), "
                    "origen:sucursal_usuaria!id_sucursal_origen(nombre_suc), "
                    "destino:sucursal_usuaria!id_sucursal_destino(nombre_suc)")\
            .order("fecha_envio", desc=True).execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.get("/api/sucursal/lotes-transferencia/{id_sucursal}")
def sucursal_listar_lotes(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        res = db.client.table("transferencia_lote")\
            .select("*, transferencia_lote_detalle(*, producto_catalogo(*)), "
                    "origen:sucursal_usuaria!id_sucursal_origen(nombre_suc)")\
            .eq("id_sucursal_destino", id_sucursal)\
            .order("fecha_envio", desc=True).execute()
        return res.data
    except Exception as e:
        manejar_error(e, 500)

@app.put("/api/sucursal/lote-transferencia/{id_lote}/resolver")
def resolver_lote_transferencia(
    id_lote: int,
    data: ResolucionLoteRequest,
    usuario_actual: dict = Depends(obtener_usuario_actual),
    idempotency_key: str = Depends(requerir_clave_idempotencia),
):
    try:
        if data.estado == "RECHAZADO" and not (data.observacion_resolucion and data.observacion_resolucion.strip()):
            raise HTTPException(status_code=400, detail="Debes indicar una observación para rechazar el lote.")

        return ejecutar_operacion_idempotente(idempotency_key, usuario_actual, "resolver_lote_transferencia", {
            "p_id_lote": id_lote,
            "p_estado": data.estado,
            "p_id_usuario": usuario_actual["id_usuario"],
            "p_observacion_resolucion": data.observacion_resolucion,
        })
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 400)


# --- ENDPOINT LISTAR SUCURSALES (CORREGIDO) ---
@app.get("/api/sucursales-listado")
def listar_sucursales(usuario_actual: dict = Depends(obtener_usuario_actual)):
    # Excluir "Administrador Principal" de la lista de sedes para transferencias
    res = db.client.table("sucursal_usuaria")\
        .select("id_suc, nombre_suc")\
        .neq("nombre_suc", "Administrador Principal")\
        .execute()
    return res.data


# =============================================
# NUEVOS ENDPOINTS PARA GESTIÓN DE CSVs
# =============================================

def _csv_storage_path(ruta_archivo: str) -> Optional[str]:
    if not ruta_archivo.startswith(CSV_STORAGE_PREFIX):
        return None
    object_path = ruta_archivo[len(CSV_STORAGE_PREFIX):]
    if not object_path or ".." in Path(object_path).parts:
        raise ValueError("La ruta del objeto CSV no es válida")
    return object_path


def _csv_local_path(ruta_archivo: str) -> Path:
    archivo_path = Path(ruta_archivo).resolve()
    csv_dir = (CURRENT_DIR / "csv_generados").resolve()
    try:
        archivo_path.relative_to(csv_dir)
    except ValueError as error:
        raise ValueError("La ruta del CSV legado está fuera del directorio permitido") from error
    return archivo_path


def _eliminar_archivo_csv(ruta_archivo: str):
    """Elimina un objeto de Storage o un archivo local legado, si existe."""
    object_path = _csv_storage_path(ruta_archivo)
    if object_path is not None:
        db.client.storage.from_(CSV_STORAGE_BUCKET).remove([object_path])
        return

    archivo_path = _csv_local_path(ruta_archivo)
    if archivo_path.exists():
        archivo_path.unlink()


def limpiar_csvs_expirados():
    """Elimina objetos CSV expirados y actualiza su estado en la base de datos."""
    try:
        fecha_actual = datetime.now(timezone.utc).isoformat()
        res = db.client.table("csv_generados")\
            .select("*")\
            .eq("estado", "ACTIVO")\
            .lt("fecha_expiracion", fecha_actual)\
            .execute()

        for csv_exp in res.data:
            _eliminar_archivo_csv(csv_exp["ruta_archivo"])
            db.client.table("csv_generados")\
                .update({"estado": "EXPIRADO"})\
                .eq("id_csv", csv_exp["id_csv"])\
                .execute()

        fecha_limite = (datetime.now(timezone.utc) - timedelta(days=90)).isoformat()
        db.client.table("csv_generados")\
            .delete()\
            .eq("estado", "EXPIRADO")\
            .lt("fecha_expiracion", fecha_limite)\
            .execute()
    except Exception as error:
        registrar_evento_seguridad(
            "ERROR_LIMPIEZA_CSV",
            f"{type(error).__name__}: {error}",
        )


# --- ENDPOINTS PARA CSVs (CORREGIDOS) ---

@app.post("/api/sucursal/csv-entregas/generar")
def generar_csv_entregas(data: CSVGeneradoRequest, usuario_actual: dict = Depends(obtener_usuario_actual)):
    """
    Genera un archivo CSV con los datos de las entregas seleccionadas.
    """
    verificar_acceso_sucursal(usuario_actual, data.id_sucursal)
    try:
        # 1. Generar folio único
        fecha_actual = datetime.now()
        fecha_actual_str = fecha_actual.strftime("%Y%m%d")
        hora_actual = fecha_actual.strftime("%H%M%S")
        folio = f"CSV-{fecha_actual_str}-{hora_actual}-{uuid.uuid4().hex[:8]}"
        
        # 2. Obtener datos de las entregas seleccionadas
        entregas_data = []
        
        for id_entrega in data.id_entregas:
            # Consultar datos de la entrega con todos los detalles necesarios
            res_entrega = db.client.table("entrega_insumo")\
                .select(
                    "id_entrega, id_sucursal, fecha_entrega, "
                    "colaborador(rut, nombre, apellido), "
                    "detalle_entrega(cantidad, talla, producto_catalogo(nombre_item))"
                )\
                .eq("id_entrega", id_entrega)\
                .execute()
            
            if res_entrega.data:
                entrega = res_entrega.data[0]
                if entrega.get("id_sucursal") != data.id_sucursal:
                    raise HTTPException(status_code=403, detail="La entrega no pertenece a la sucursal")
                colab = entrega.get("colaborador", {})
                detalles = entrega.get("detalle_entrega", [])
                
                # Si la entrega no tiene detalles, la saltamos
                if not detalles:
                    continue
                
                for detalle in detalles:
                    prod = detalle.get("producto_catalogo", {})
                    # Formatear fecha correctamente
                    fecha_entrega = entrega.get("fecha_entrega", "")
                    if fecha_entrega:
                        try:
                            # Si es string ISO, convertir a datetime y formatear
                            if isinstance(fecha_entrega, str):
                                dt = datetime.fromisoformat(fecha_entrega.replace('Z', '+00:00'))
                                fecha_entrega = dt.strftime("%Y-%m-%d %H:%M:%S")
                        except:
                            pass
                    
                    entregas_data.append({
                        "folio": folio,
                        "fecha_entrega": fecha_entrega,
                        "rut_trabajador": colab.get("rut", ""),
                        "nombre_trabajador": f"{colab.get('nombre', '')} {colab.get('apellido', '')}".strip(),
                        "sucursal": data.id_sucursal,
                        "producto": prod.get("nombre_item", ""),
                        "talla": detalle.get("talla", ""),
                        "cantidad": detalle.get("cantidad", 0)
                    })
        
        if not entregas_data:
            raise HTTPException(
                status_code=400, 
                detail="No se encontraron entregas válidas con detalles de productos"
            )
        
        # 3. Generar CSV UTF-8 con BOM para Excel y almacenarlo de forma privada.
        salida_csv = io.StringIO(newline="")
        writer = csv.DictWriter(salida_csv, fieldnames=[
                "folio", "fecha_entrega", "rut_trabajador", "nombre_trabajador",
                "sucursal", "producto", "talla", "cantidad"
        ])
        writer.writeheader()
        writer.writerows(entregas_data)
        contenido_csv = ("\ufeff" + salida_csv.getvalue()).encode("utf-8")
        object_path = f"sucursales/{data.id_sucursal}/{folio}.csv"
        ruta_storage = f"{CSV_STORAGE_PREFIX}{object_path}"
        try:
            db.client.storage.from_(CSV_STORAGE_BUCKET).upload(
                object_path,
                contenido_csv,
                {"content-type": "text/csv", "upsert": "false"},
            )
        except Exception:
            try:
                _eliminar_archivo_csv(ruta_storage)
            except Exception as cleanup_error:
                registrar_evento_seguridad(
                    "ERROR_LIMPIEZA_CSV",
                    f"Fallo al subir CSV {folio}; {type(cleanup_error).__name__}: {cleanup_error}",
                )
            raise
        
        # 4. Calcular fecha de expiración (30 días) con timezone UTC
        fecha_generacion = datetime.now(timezone.utc)
        fecha_expiracion = fecha_generacion + timedelta(days=30)
        
        try:
            db.client.table("csv_generados").insert({
                "folio": folio,
                "id_sucursal": data.id_sucursal,
                "id_usuario_genera": usuario_actual["id_usuario"],
                "fecha_generacion": fecha_generacion.isoformat(),
                "fecha_expiracion": fecha_expiracion.isoformat(),
                "cantidad_registros": len(entregas_data),
                "ruta_archivo": ruta_storage,
                "estado": "ACTIVO"
            }).execute()
        except Exception:
            try:
                _eliminar_archivo_csv(ruta_storage)
            except Exception as cleanup_error:
                registrar_evento_seguridad(
                    "ERROR_LIMPIEZA_CSV",
                    f"Fallo al registrar CSV {folio}; {type(cleanup_error).__name__}: {cleanup_error}",
                )
            raise
        
        # 7. Limpiar CSVs expirados
        limpiar_csvs_expirados()
        
        return {
            "status": "success",
            "folio": folio,
            "fecha_generacion": fecha_generacion.strftime("%Y-%m-%d %H:%M:%S"),
            "cantidad_registros": len(entregas_data),
            "mensaje": f"CSV generado exitosamente con folio {folio}",
            "url_descarga": f"/api/sucursal/csv-entregas/descargar/{folio}"
        }
        
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 500)


@app.get("/api/sucursal/csv-entregas/historial/{id_sucursal}")
def listar_csv_generados(id_sucursal: int, usuario_actual: dict = Depends(obtener_usuario_actual)):
    """
    Lista todos los CSVs activos (no expirados) generados por una sucursal.
    """
    verificar_acceso_sucursal(usuario_actual, id_sucursal)
    try:
        # Obtener CSVs activos y no expirados
        fecha_actual = datetime.now(timezone.utc).isoformat()
        res = db.client.table("csv_generados")\
            .select("*")\
            .eq("id_sucursal", id_sucursal)\
            .eq("estado", "ACTIVO")\
            .gte("fecha_expiracion", fecha_actual)\
            .order("fecha_generacion", desc=True)\
            .execute()
        
        # Formatear fechas para el frontend
        for item in res.data:
            item.pop("ruta_archivo", None)
            if item.get("fecha_generacion"):
                try:
                    dt = datetime.fromisoformat(item["fecha_generacion"])
                    item["fecha_generacion"] = dt.strftime("%Y-%m-%d %H:%M:%S")
                except:
                    pass
            if item.get("fecha_expiracion"):
                try:
                    dt = datetime.fromisoformat(item["fecha_expiracion"])
                    item["fecha_expiracion"] = dt.strftime("%Y-%m-%d %H:%M:%S")
                except:
                    pass
        
        return res.data
    except Exception as e:
        manejar_error(e, 500)


@app.get("/api/sucursal/csv-entregas/descargar/{folio}")
def descargar_csv(folio: str, usuario_actual: dict = Depends(obtener_usuario_actual)):
    """
    Descarga un archivo CSV por su folio.
    """
    try:
        # Buscar el registro en BD
        res = db.client.table("csv_generados")\
            .select("*")\
            .eq("folio", folio)\
            .eq("estado", "ACTIVO")\
            .execute()

        if not res.data:
            raise HTTPException(status_code=404, detail="CSV no encontrado o expirado")

        csv_data = res.data[0]
        verificar_acceso_sucursal(usuario_actual, csv_data["id_sucursal"])

        # Verificar fecha de expiración
        fecha_expiracion = datetime.fromisoformat(csv_data["fecha_expiracion"])
        if datetime.now(timezone.utc) > fecha_expiracion:
            _eliminar_archivo_csv(csv_data["ruta_archivo"])
            db.client.table("csv_generados")\
                .update({"estado": "EXPIRADO"})\
                .eq("folio", folio)\
                .execute()
            raise HTTPException(status_code=410, detail="CSV expirado")
        
        object_path = _csv_storage_path(csv_data["ruta_archivo"])
        nombre_seguro = re.sub(r"[^A-Za-z0-9_-]", "_", folio)
        if object_path is not None:
            contenido = db.client.storage.from_(CSV_STORAGE_BUCKET).download(object_path)
            return Response(
                content=contenido,
                media_type="text/csv",
                headers={"Content-Disposition": f'attachment; filename="{nombre_seguro}.csv"'},
            )

        archivo_path = _csv_local_path(csv_data["ruta_archivo"])
        if not archivo_path.is_file():
            raise HTTPException(status_code=404, detail="Archivo físico no encontrado")
        return FileResponse(
            path=str(archivo_path),
            media_type="text/csv",
            filename=f"{nombre_seguro}.csv"
        )
        
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 500)


@app.delete("/api/sucursal/csv-entregas/eliminar/{folio}")
def eliminar_csv(folio: str, usuario_actual: dict = Depends(obtener_usuario_actual)):
    """
    Elimina manualmente un archivo CSV y su registro en la base de datos.
    """
    try:
        res = db.client.table("csv_generados")\
            .select("*")\
            .eq("folio", folio)\
            .execute()

        if not res.data:
            raise HTTPException(status_code=404, detail="CSV no encontrado")

        csv_data = res.data[0]
        verificar_acceso_sucursal(usuario_actual, csv_data["id_sucursal"])

        _eliminar_archivo_csv(csv_data["ruta_archivo"])
        
        # Eliminar registro de BD
        db.client.table("csv_generados")\
            .delete()\
            .eq("folio", folio)\
            .execute()
        
        return {"status": "success", "message": "CSV eliminado correctamente"}
        
    except HTTPException:
        raise
    except Exception as e:
        manejar_error(e, 500)