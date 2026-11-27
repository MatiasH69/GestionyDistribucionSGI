"""Validaciones de las nuevas facturas con comprobante privado."""

import base64
import binascii
import hashlib
import re
from dataclasses import dataclass


MAX_COMPROBANTE_BYTES = 10_000_000
MAX_COMPROBANTE_BASE64 = ((MAX_COMPROBANTE_BYTES + 2) // 3) * 4


def normalizar_rut(valor: str) -> str:
    if not isinstance(valor, str):
        raise ValueError("RUT inválido.")
    valor = valor.strip()
    if not re.fullmatch(r"(?:[0-9]{1,8}|[0-9]{1,2}(?:\.[0-9]{3}){2})-[0-9kK]", valor):
        raise ValueError("El RUT debe incluir el dígito verificador.")
    cuerpo, digito = valor.replace(".", "").upper().split("-")
    numero = int(cuerpo)
    if numero == 0:
        raise ValueError("RUT inválido.")
    cuerpo = str(numero)
    suma = sum(int(cifra) * (2 + indice % 6) for indice, cifra in enumerate(reversed(cuerpo)))
    resto = 11 - suma % 11
    esperado = "0" if resto == 11 else "K" if resto == 10 else str(resto)
    if digito != esperado:
        raise ValueError("El dígito verificador del RUT no es válido.")
    return f"{cuerpo}-{digito}"


@dataclass(frozen=True)
class Comprobante:
    contenido: bytes
    tipo: str
    extension: str
    huella: str


def validar_comprobante(contenido_base64: str) -> Comprobante:
    if not isinstance(contenido_base64, str) or not contenido_base64 or len(contenido_base64) > MAX_COMPROBANTE_BASE64:
        raise ValueError("El comprobante debe tener hasta 10 MB.")
    try:
        contenido = base64.b64decode(contenido_base64, validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("El comprobante no tiene una codificación válida.") from None
    if not contenido or len(contenido) > MAX_COMPROBANTE_BYTES:
        raise ValueError("El comprobante debe tener hasta 10 MB.")
    if contenido.startswith(b"%PDF-"):
        tipo, extension = "application/pdf", "pdf"
    elif contenido.startswith(b"\xff\xd8\xff"):
        tipo, extension = "image/jpeg", "jpg"
    elif contenido.startswith(b"\x89PNG\r\n\x1a\n"):
        tipo, extension = "image/png", "png"
    else:
        raise ValueError("El comprobante debe ser PDF, JPG o PNG.")
    return Comprobante(contenido, tipo, extension, hashlib.sha256(contenido).hexdigest())
