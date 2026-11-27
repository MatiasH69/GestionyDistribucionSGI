#!/usr/bin/env python3
"""Crea, verifica y restaura respaldos cifrados de Supabase Storage."""

import argparse
import hashlib
import io
import json
import mimetypes
import os
import re
import sys
import zipfile
from collections import Counter
from datetime import datetime, timezone
from getpass import getpass
from pathlib import Path, PurePosixPath
from typing import Dict, List, Optional, Tuple
from urllib.parse import urlparse

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC

PROJECT_ROOT = Path(__file__).resolve().parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from database import SupabaseManager

DEFAULT_BUCKET = "csv-entregas"
DEFAULT_BACKUP_DIR = Path.home() / "SGI_Backups" / "storage_csv"
_MAGIC = b"SGISTOR1"
_SALT_SIZE = 16
_NONCE_SIZE = 12
_KEY_SIZE = 32
_KDF_ITERATIONS = 600_000
_PAGE_SIZE = 100


def calcular_sha256(datos: bytes) -> str:
    return hashlib.sha256(datos).hexdigest()


def _validar_ruta_objeto(path: str) -> str:
    if (
        not isinstance(path, str)
        or not path
        or path == "."
        or "\\" in path
        or ":" in path
        or path.startswith("/")
        or any(ord(caracter) < 32 or ord(caracter) == 127 for caracter in path)
    ):
        raise ValueError("El manifiesto contiene una ruta de objeto no válida.")
    ruta = PurePosixPath(path)
    if ruta.is_absolute() or ruta.as_posix() != path or any(
        parte in ("", ".", "..") for parte in ruta.parts
    ):
        raise ValueError("El manifiesto contiene una ruta de objeto no válida.")
    return path


def listar_objetos_recursivo(
    db: SupabaseManager,
    bucket: str,
    prefijo: str = "",
) -> List[str]:
    """Lista todos los objetos del prefijo, recorriendo todas las páginas y carpetas."""
    objetos: List[str] = []
    offset = 0
    while True:
        elementos = db.client.storage.from_(bucket).list(
            prefijo,
            options={
                "limit": _PAGE_SIZE,
                "offset": offset,
                "sortBy": {"column": "name", "order": "asc"},
            },
        )
        if not isinstance(elementos, list):
            raise RuntimeError("Supabase Storage devolvió una lista inválida.")

        for item in elementos:
            nombre = item.get("name")
            if not nombre or nombre.startswith("."):
                continue
            ruta_completa = f"{prefijo}/{nombre}".lstrip("/")
            _validar_ruta_objeto(ruta_completa)
            if item.get("metadata") is None and item.get("id") is None:
                objetos.extend(listar_objetos_recursivo(db, bucket, ruta_completa))
            else:
                objetos.append(ruta_completa)

        if len(elementos) < _PAGE_SIZE:
            break
        offset += len(elementos)

    return objetos


def _derivar_clave(password: str, salt: bytes) -> bytes:
    if not isinstance(password, str) or len(password) < 12:
        raise ValueError("La contraseña del respaldo debe tener al menos 12 caracteres.")
    kdf = PBKDF2HMAC(
        algorithm=hashes.SHA256(),
        length=_KEY_SIZE,
        salt=salt,
        iterations=_KDF_ITERATIONS,
    )
    return kdf.derive(password.encode("utf-8"))


def _cifrar_respaldo(contenido: bytes, password: str) -> bytes:
    salt = os.urandom(_SALT_SIZE)
    nonce = os.urandom(_NONCE_SIZE)
    cabecera = _MAGIC + salt + nonce
    return cabecera + AESGCM(_derivar_clave(password, salt)).encrypt(
        nonce,
        contenido,
        cabecera,
    )


def _descifrar_respaldo(ruta_respaldo: Path, password: str) -> bytes:
    datos = Path(ruta_respaldo).read_bytes()
    longitud_cabecera = len(_MAGIC) + _SALT_SIZE + _NONCE_SIZE
    if len(datos) <= longitud_cabecera + 16 or not datos.startswith(_MAGIC):
        raise ValueError("El archivo no es un respaldo SGI cifrado válido.")

    salt_inicio = len(_MAGIC)
    salt = datos[salt_inicio:salt_inicio + _SALT_SIZE]
    nonce_inicio = salt_inicio + _SALT_SIZE
    nonce = datos[nonce_inicio:nonce_inicio + _NONCE_SIZE]
    cabecera = datos[:longitud_cabecera]
    try:
        return AESGCM(_derivar_clave(password, salt)).decrypt(
            nonce,
            datos[longitud_cabecera:],
            cabecera,
        )
    except InvalidTag as error:
        raise ValueError("Contraseña incorrecta o respaldo cifrado dañado.") from error


def ejecutar_respaldo(
    db: SupabaseManager,
    bucket: str = DEFAULT_BUCKET,
    directorio_salida: Optional[Path] = None,
    password: Optional[str] = None,
) -> Dict:
    """Descarga objetos en memoria y escribe únicamente un archivo cifrado."""
    if password is None:
        raise ValueError("Se requiere una contraseña para cifrar el respaldo.")
    if len(password) < 12:
        raise ValueError("La contraseña del respaldo debe tener al menos 12 caracteres.")
    if directorio_salida is None:
        directorio_salida = DEFAULT_BACKUP_DIR

    directorio_salida = Path(directorio_salida).resolve()
    directorio_salida.mkdir(parents=True, exist_ok=True)
    project_host = urlparse(db._url).hostname
    if not project_host:
        raise ValueError("No se pudo identificar el proyecto Supabase de origen.")

    rutas_objetos = listar_objetos_recursivo(db, bucket)
    if len(rutas_objetos) != len(set(rutas_objetos)):
        raise RuntimeError("Supabase Storage devolvió rutas de objeto duplicadas.")

    archivos_info: List[Dict] = []
    total_bytes = 0
    buffer_zip = io.BytesIO()
    with zipfile.ZipFile(buffer_zip, "w", zipfile.ZIP_DEFLATED) as archivo_zip:
        for ruta in rutas_objetos:
            contenido = db.client.storage.from_(bucket).download(ruta)
            archivo_zip.writestr(f"files/{ruta}", contenido)
            tamano = len(contenido)
            total_bytes += tamano
            archivos_info.append({
                "path": ruta,
                "size_bytes": tamano,
                "sha256": calcular_sha256(contenido),
            })

        manifiesto = {
            "version": "1.0",
            "tipo": "supabase_storage_backup",
            "bucket": bucket,
            "supabase_host": project_host,
            "fecha_utc": datetime.now(timezone.utc).isoformat(),
            "total_archivos": len(archivos_info),
            "total_bytes": total_bytes,
            "archivos": archivos_info,
        }
        archivo_zip.writestr(
            "manifest.json",
            json.dumps(manifiesto, indent=2, ensure_ascii=False),
        )

    sello_tiempo = datetime.now(timezone.utc).strftime("%Y%m%d_%H%M%S_%f")
    bucket_archivo = re.sub(r"[^A-Za-z0-9_-]", "_", bucket)
    ruta_final = directorio_salida / f"backup_{bucket_archivo}_{sello_tiempo}.zip.enc"
    ruta_temporal = ruta_final.with_suffix(ruta_final.suffix + ".tmp")
    try:
        ruta_temporal.write_bytes(_cifrar_respaldo(buffer_zip.getvalue(), password))
        os.replace(ruta_temporal, ruta_final)
    finally:
        if ruta_temporal.exists():
            ruta_temporal.unlink()

    return {
        "status": "success",
        "bucket": bucket,
        "total_archivos": len(archivos_info),
        "total_bytes": total_bytes,
        "ruta_respaldo": str(ruta_final),
    }


def _leer_y_validar_respaldo(
    ruta_respaldo: Path,
    password: str,
) -> Tuple[Dict, Dict[str, bytes]]:
    archivo_cifrado = _descifrar_respaldo(ruta_respaldo, password)
    try:
        with zipfile.ZipFile(io.BytesIO(archivo_cifrado), "r") as archivo_zip:
            nombres = archivo_zip.namelist()
            if nombres.count("manifest.json") != 1:
                raise ValueError("Falta un manifiesto único en el respaldo.")
            manifiesto = json.loads(archivo_zip.read("manifest.json"))
    except (zipfile.BadZipFile, json.JSONDecodeError) as error:
        raise ValueError("El contenido descifrado no es un respaldo válido.") from error

    if (
        not isinstance(manifiesto, dict)
        or manifiesto.get("version") != "1.0"
        or manifiesto.get("tipo") != "supabase_storage_backup"
        or not isinstance(manifiesto.get("bucket"), str)
        or not isinstance(manifiesto.get("supabase_host"), str)
        or not isinstance(manifiesto.get("archivos"), list)
    ):
        raise ValueError("El manifiesto del respaldo no tiene un formato válido.")

    contenidos: Dict[str, bytes] = {}
    with zipfile.ZipFile(io.BytesIO(archivo_cifrado), "r") as archivo_zip:
        nombres_zip = archivo_zip.namelist()
        nombres_contados = set(nombres_zip)
        cantidad_nombres = Counter(nombres_zip)
        for item in manifiesto["archivos"]:
            if not isinstance(item, dict):
                raise ValueError("El manifiesto contiene un elemento no válido.")
            ruta = _validar_ruta_objeto(item.get("path"))
            if ruta in contenidos:
                raise ValueError("El manifiesto contiene rutas duplicadas.")
            tamano_esperado = item.get("size_bytes")
            hash_esperado = item.get("sha256")
            if (
                not isinstance(tamano_esperado, int)
                or isinstance(tamano_esperado, bool)
                or tamano_esperado < 0
                or not isinstance(hash_esperado, str)
                or not re.fullmatch(r"[0-9a-f]{64}", hash_esperado)
            ):
                raise ValueError(f"Metadatos inválidos para {ruta}.")

            nombre_zip = f"files/{ruta}"
            if cantidad_nombres[nombre_zip] != 1:
                raise ValueError(f"Falta un archivo único en el respaldo: {ruta}.")
            contenido = archivo_zip.read(nombre_zip)
            if len(contenido) != tamano_esperado:
                raise ValueError(f"Tamaño discordante para {ruta}.")
            if calcular_sha256(contenido) != hash_esperado:
                raise ValueError(f"Checksum SHA-256 discordante para {ruta}.")
            contenidos[ruta] = contenido

        nombres_esperados = {"manifest.json"} | {
            f"files/{ruta}" for ruta in contenidos
        }
        if (
            nombres_contados != nombres_esperados
            or len(nombres_zip) != len(nombres_esperados)
        ):
            raise ValueError("El respaldo contiene archivos no declarados en el manifiesto.")

    total_archivos = manifiesto.get("total_archivos")
    total_bytes = manifiesto.get("total_bytes")
    if (
        not isinstance(total_archivos, int)
        or isinstance(total_archivos, bool)
        or total_archivos != len(contenidos)
    ):
        raise ValueError("El total de archivos del manifiesto no coincide.")
    if (
        not isinstance(total_bytes, int)
        or isinstance(total_bytes, bool)
        or total_bytes != sum(map(len, contenidos.values()))
    ):
        raise ValueError("El total de bytes del manifiesto no coincide.")
    return manifiesto, contenidos


def verificar_respaldo(ruta_respaldo: Path, password: str) -> Dict:
    """Comprueba autenticidad criptográfica, estructura y hashes de un respaldo."""
    try:
        manifiesto, contenidos = _leer_y_validar_respaldo(ruta_respaldo, password)
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile) as error:
        return {
            "status": "error",
            "total_esperado": 0,
            "verificados_correctos": 0,
            "errores": [str(error)],
        }

    return {
        "status": "success",
        "total_esperado": len(manifiesto["archivos"]),
        "verificados_correctos": len(contenidos),
        "errores": [],
    }


def restaurar_respaldo(
    db: SupabaseManager,
    ruta_respaldo: Path,
    password: str,
    bucket_destino: Optional[str] = None,
    dry_run: bool = True,
    allow_different_project: bool = False,
    overwrite: bool = False,
) -> Dict:
    """Valida todo el archivo antes de restaurar; por defecto no escribe cambios."""
    manifiesto, contenidos = _leer_y_validar_respaldo(ruta_respaldo, password)
    host_destino = urlparse(db._url).hostname
    host_origen = manifiesto["supabase_host"]
    if not host_destino:
        raise ValueError("No se pudo identificar el proyecto Supabase de destino.")
    if host_destino.lower() != host_origen.lower() and not allow_different_project:
        raise ValueError(
            "El proyecto destino no coincide con el origen del respaldo. "
            "Usa allow_different_project solo tras verificar el destino aislado."
        )

    bucket = bucket_destino or manifiesto["bucket"]
    restaurados: List[str] = []
    for ruta, contenido in contenidos.items():
        if not dry_run:
            content_type = mimetypes.guess_type(ruta, strict=False)[0] or "application/octet-stream"
            db.client.storage.from_(bucket).upload(
                ruta,
                contenido,
                {
                    "content-type": content_type,
                    "upsert": "true" if overwrite else "false",
                },
            )
        restaurados.append(ruta)

    return {
        "status": "success",
        "dry_run": dry_run,
        "bucket_destino": bucket,
        "host_destino": host_destino,
        "total_restaurados": len(restaurados),
        "archivos": restaurados,
    }


def _pedir_password(confirmar: bool = False) -> str:
    password = getpass("Contraseña del respaldo: ")
    if len(password) < 12:
        raise ValueError("Usa una contraseña de al menos 12 caracteres.")
    if confirmar and password != getpass("Repite la contraseña: "):
        raise ValueError("Las contraseñas no coinciden.")
    return password


def main():
    parser = argparse.ArgumentParser(
        description="Gestor de respaldos cifrados de Supabase Storage."
    )
    subparsers = parser.add_subparsers(dest="comando", required=True)

    parser_backup = subparsers.add_parser("backup", help="Crear respaldo cifrado")
    parser_backup.add_argument("--bucket", default=DEFAULT_BUCKET)
    parser_backup.add_argument("--output-dir", default=str(DEFAULT_BACKUP_DIR))

    parser_verify = subparsers.add_parser("verify", help="Verificar respaldo cifrado")
    parser_verify.add_argument("--backup", required=True, help="Archivo .zip.enc")

    parser_restore = subparsers.add_parser(
        "restore",
        help="Simular restauración; requiere --apply para escribir",
    )
    parser_restore.add_argument("--backup", required=True, help="Archivo .zip.enc")
    parser_restore.add_argument("--bucket", default=None, help="Bucket destino")
    modo_restore = parser_restore.add_mutually_exclusive_group()
    modo_restore.add_argument("--apply", action="store_true", help="Ejecutar la restauración")
    modo_restore.add_argument("--dry-run", action="store_true", help="Opción por defecto")
    parser_restore.add_argument(
        "--allow-different-project",
        action="store_true",
        help="Permitir explícitamente restaurar en otro proyecto",
    )
    parser_restore.add_argument(
        "--overwrite",
        action="store_true",
        help="Permitir reemplazar objetos existentes (requiere --apply)",
    )

    args = parser.parse_args()
    try:
        if args.comando == "backup":
            password = _pedir_password(confirmar=True)
            db = SupabaseManager()
            resultado = ejecutar_respaldo(
                db,
                bucket=args.bucket,
                directorio_salida=Path(args.output_dir),
                password=password,
            )
            print(f"Respaldo cifrado completado: {resultado['ruta_respaldo']}")
            print(f"Objetos: {resultado['total_archivos']}; bytes sin comprimir: {resultado['total_bytes']}")
            return

        if args.comando == "verify":
            resultado = verificar_respaldo(
                Path(args.backup),
                _pedir_password(),
            )
            if resultado["status"] != "success":
                print("Verificación fallida: " + "; ".join(resultado["errores"]))
                raise SystemExit(1)
            print(
                "Verificación exitosa: "
                f"{resultado['verificados_correctos']}/{resultado['total_esperado']} archivos."
            )
            return

        if args.overwrite and not args.apply:
            parser.error("--overwrite requiere --apply.")
        password = _pedir_password()
        db = SupabaseManager()
        host_destino = urlparse(db._url).hostname
        manifiesto, _ = _leer_y_validar_respaldo(Path(args.backup), password)
        bucket_destino = args.bucket or manifiesto["bucket"]
        if args.apply:
            print(f"Destino de restauración: proyecto {host_destino}, bucket {bucket_destino}")
            if input(f"Escribe exactamente '{host_destino}' para confirmar: ").strip() != host_destino:
                raise ValueError("Confirmación del destino incorrecta; no se realizaron cambios.")

        resultado = restaurar_respaldo(
            db,
            Path(args.backup),
            password=password,
            bucket_destino=bucket_destino,
            dry_run=not args.apply,
            allow_different_project=args.allow_different_project,
            overwrite=args.overwrite,
        )
        modo = "SIMULACIÓN" if resultado["dry_run"] else "REAL"
        print(
            f"{modo}: {resultado['total_restaurados']} objetos hacia "
            f"{resultado['host_destino']} / {resultado['bucket_destino']}."
        )
        if resultado["dry_run"]:
            print("No se escribió ningún objeto. Usa --apply para confirmar la restauración.")
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
