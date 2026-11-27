"""Preparación y transporte SMTP para futuras notificaciones de SGI."""

import os
import smtplib
import ssl
from dataclasses import dataclass, field
from datetime import datetime
from email.headerregistry import Address
from email.message import EmailMessage
from html import escape
from typing import Mapping, Optional, Sequence


class CorreoDeshabilitadoError(RuntimeError):
    pass


class CorreoEnvioError(RuntimeError):
    def __init__(self, mensaje: str, incierto: bool):
        super().__init__(mensaje)
        self.incierto = incierto


def _direccion(valor: str) -> Address:
    if not isinstance(valor, str) or not valor or valor != valor.strip() or "\r" in valor or "\n" in valor:
        raise ValueError("Dirección de correo inválida.")
    try:
        direccion = Address(addr_spec=valor)
    except (ValueError, TypeError) as error:
        raise ValueError("Dirección de correo inválida.") from error
    if not direccion.username or not direccion.domain:
        raise ValueError("Dirección de correo inválida.")
    return direccion


@dataclass(frozen=True)
class ConfiguracionSMTP:
    host: str
    puerto: int
    usuario: str
    password: str = field(repr=False)
    remitente: str

    @classmethod
    def desde_entorno(cls, entorno: Optional[Mapping[str, str]] = None):
        variables = os.environ if entorno is None else entorno
        habilitado = variables.get("SGI_SMTP_ENABLED", "false").strip().lower()
        if habilitado == "false":
            raise CorreoDeshabilitadoError("El correo SMTP está deshabilitado.")
        if habilitado != "true":
            raise ValueError("SGI_SMTP_ENABLED debe ser true o false.")
        host = variables.get("SGI_SMTP_HOST", "").strip()
        usuario = variables.get("SGI_SMTP_USER", "").strip()
        password = variables.get("SGI_SMTP_PASSWORD", "")
        remitente = variables.get("SGI_SMTP_FROM", "").strip()
        puerto_texto = variables.get("SGI_SMTP_PORT", "587").strip()
        if not host or any(c.isspace() for c in host) or not usuario or not password or not remitente:
            raise ValueError("Falta configuración SMTP obligatoria o el host no es válido.")
        try:
            puerto = int(puerto_texto)
        except ValueError as error:
            raise ValueError("El puerto SMTP debe ser un número válido.") from error
        if not 1 <= puerto <= 65535:
            raise ValueError("El puerto SMTP está fuera de rango.")
        _direccion(remitente)
        return cls(host=host, puerto=puerto, usuario=usuario, password=password, remitente=remitente)


@dataclass(frozen=True)
class DetallePrenda:
    nombre: str
    talla: str
    cantidad: int


def crear_correo_notificacion(
    remitente: str,
    destinatario: str,
    tipo: str,
    fecha: datetime,
    sucursal: str,
    colaborador: Optional[str],
    detalles: Sequence[DetallePrenda],
    motivo: Optional[str] = None,
    movimiento: Optional[str] = None,
) -> EmailMessage:
    if tipo not in ("entrega", "salida"):
        raise ValueError("Tipo de notificación inválido.")
    if not isinstance(fecha, datetime) or fecha.utcoffset() is None:
        raise ValueError("La fecha de la notificación requiere zona horaria.")
    if not sucursal or not sucursal.strip() or not detalles:
        raise ValueError("Faltan datos de la notificación.")
    if tipo == "entrega" and (not colaborador or not colaborador.strip()):
        raise ValueError("La entrega requiere un colaborador.")
    if tipo == "salida" and (
        not motivo or not motivo.strip() or not movimiento or not movimiento.strip()
    ):
        raise ValueError("El movimiento requiere tipo y motivo.")
    for detalle in detalles:
        if (not detalle.nombre.strip() or not detalle.talla.strip()
                or not isinstance(detalle.cantidad, int) or isinstance(detalle.cantidad, bool)
                or detalle.cantidad <= 0):
            raise ValueError("El detalle de prendas no es válido.")

    titulo = "Entrega de indumentaria" if tipo == "entrega" else "Movimiento de indumentaria"
    fecha_texto = fecha.isoformat(timespec="minutes")
    campos = [("Fecha", fecha_texto), ("Sucursal", sucursal)]
    if colaborador:
        campos.append(("Colaborador", colaborador))
    if movimiento:
        campos.append(("Movimiento", movimiento))
    if motivo:
        campos.append(("Motivo", motivo))
    lineas = [titulo, ""] + [f"{nombre}: {valor}" for nombre, valor in campos]
    lineas += ["", "Prendas:"] + [
        f"- {detalle.nombre} | Talla: {detalle.talla} | Cantidad: {detalle.cantidad}"
        for detalle in detalles
    ]
    filas = "".join(
        f"<tr><td>{escape(detalle.nombre)}</td><td>{escape(detalle.talla)}</td>"
        f"<td>{detalle.cantidad}</td></tr>" for detalle in detalles
    )
    campos_html = "".join(
        f"<p><strong>{escape(nombre)}:</strong> {escape(valor)}</p>" for nombre, valor in campos
    )
    html = (
        '<!doctype html><html lang="es"><body style="font-family:Arial,sans-serif;color:#1f2937">'
        '<div style="max-width:640px;margin:auto;padding:24px">'
        f'<h1 style="color:#1d4e89">{escape(titulo)}</h1>{campos_html}'
        '<table style="border-collapse:collapse;width:100%" border="1" cellpadding="8">'
        '<thead><tr><th>Prenda</th><th>Talla</th><th>Cantidad</th></tr></thead>'
        f'<tbody>{filas}</tbody></table><p>Notificación de SGI.</p></div></body></html>'
    )
    mensaje = EmailMessage()
    mensaje["From"] = _direccion(remitente)
    mensaje["To"] = _direccion(destinatario)
    mensaje["Subject"] = f"SGI - {titulo}"
    mensaje.set_content("\n".join(lineas))
    mensaje.add_alternative(html, subtype="html")
    return mensaje


def enviar_correo_smtp(configuracion: ConfiguracionSMTP, mensaje: EmailMessage):
    if len(mensaje.get_all("To", [])) != 1 or mensaje.get_all("Cc") or mensaje.get_all("Bcc"):
        raise ValueError("El mensaje debe tener un único destinatario.")
    destinatarios = mensaje["To"].addresses
    if len(destinatarios) != 1 or not destinatarios[0].username or not destinatarios[0].domain:
        raise ValueError("El mensaje debe tener un único destinatario válido.")
    if len(mensaje.get_all("From", [])) != 1 or mensaje["From"].addresses != (_direccion(configuracion.remitente),):
        raise ValueError("El remitente no coincide con la configuración SMTP.")
    fase_envio = False
    try:
        with smtplib.SMTP(configuracion.host, configuracion.puerto, timeout=10) as servidor:
            servidor.ehlo()
            servidor.starttls(context=ssl.create_default_context())
            servidor.ehlo()
            servidor.login(configuracion.usuario, configuracion.password)
            fase_envio = True
            rechazados = servidor.send_message(mensaje)
            if rechazados:
                raise CorreoEnvioError("El servidor rechazó el destinatario del correo.", incierto=False)
    except smtplib.SMTPRecipientsRefused as error:
        raise CorreoEnvioError("El servidor rechazó el destinatario del correo.", incierto=False) from error
    except (OSError, smtplib.SMTPException) as error:
        raise CorreoEnvioError("No se pudo confirmar la entrega del correo mediante SMTP.", incierto=fase_envio) from error
