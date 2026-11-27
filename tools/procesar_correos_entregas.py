#!/usr/bin/env python3
"""Procesa lotes acotados de notificaciones de entregas y movimientos de stock."""

import argparse
import logging
import os
import sys
from datetime import datetime
from logging.handlers import RotatingFileHandler
from pathlib import Path
from urllib.parse import urlparse

PROJECT_ROOT = Path(__file__).resolve().parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from correo import ConfiguracionSMTP, CorreoEnvioError, DetallePrenda, crear_correo_notificacion, enviar_correo_smtp
from database import SupabaseManager
from reportes import crear_reporte_entrega_xlsx


LOG = logging.getLogger(__name__)


class ErrorConsultaEntrega(RuntimeError):
    pass


def _finalizar(db, reclamo, resultado, tipo):
    funcion = "finalizar_correo_entrega" if tipo == "entrega" else "finalizar_correo_salida"
    db.client.rpc(funcion, {
        "p_id": reclamo["id"],
        "p_token": reclamo["token_reclamo"],
        "p_resultado": resultado,
    }).execute()


def _reclamar(db, tipo):
    funcion = "reclamar_correo_entrega" if tipo == "entrega" else "reclamar_correo_salida"
    return db.client.rpc(funcion, {}).execute().data


def _crear_mensaje(db, config, reclamo, tipo):
    if tipo == "entrega":
        id_entrega = reclamo.get("id_entrega")
        if not isinstance(id_entrega, int) or isinstance(id_entrega, bool) or id_entrega <= 0:
            raise ValueError("El identificador de entrega no es válido.")
        try:
            filas = db.client.table("detalle_entrega").select(
                "cantidad,talla,producto_catalogo(nombre_item)"
            ).eq("id_entrega", id_entrega).execute().data
        except Exception as error:
            raise ErrorConsultaEntrega from error
        if not isinstance(filas, list) or not filas:
            raise ValueError("La entrega no tiene detalles.")
        detalles = [
            DetallePrenda(fila["producto_catalogo"]["nombre_item"], fila["talla"], fila["cantidad"])
            for fila in filas
        ]
        fecha = datetime.fromisoformat(reclamo["fecha_entrega"].replace("Z", "+00:00"))
        mensaje = crear_correo_notificacion(
            config.remitente, reclamo["destinatario"], "entrega", fecha,
            reclamo["sucursal"], reclamo["colaborador"], detalles,
        )
        mensaje.add_attachment(
            crear_reporte_entrega_xlsx(
                id_entrega, fecha, reclamo["sucursal"], reclamo["colaborador"], detalles,
            ),
            maintype="application",
            subtype="vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            filename=f"entrega-{id_entrega}.xlsx",
        )
        return mensaje

    fecha = datetime.fromisoformat(reclamo["fecha_salida"].replace("Z", "+00:00"))
    detalle = DetallePrenda(reclamo["prenda"], reclamo["talla"], reclamo["cantidad"])
    return crear_correo_notificacion(
        config.remitente, reclamo["destinatario"], "salida", fecha,
        reclamo["sucursal"], reclamo.get("colaborador"), [detalle],
        motivo=reclamo["motivo"], movimiento=reclamo["movimiento"],
    )


def procesar_lote(db, config, limite=20):
    if not isinstance(limite, int) or isinstance(limite, bool) or not 1 <= limite <= 100:
        raise ValueError("El límite debe estar entre 1 y 100.")
    resultados = {"enviados": 0, "reintentos": 0, "revision": 0}
    tipos = ("entrega", "salida")
    siguiente = 0
    procesados = 0
    while procesados < limite:
        reclamo_encontrado = False
        estados = []
        for desplazamiento in range(len(tipos)):
            indice = (siguiente + desplazamiento) % len(tipos)
            tipo = tipos[indice]
            reclamo = _reclamar(db, tipo)
            if not isinstance(reclamo, dict):
                raise RuntimeError("Respuesta inválida al reclamar un correo.")
            if reclamo.get("estado") in ("VACIO", "DESHABILITADO"):
                estados.append(reclamo["estado"])
                continue
            if (reclamo.get("estado") != "ENVIANDO" or not reclamo.get("id")
                    or not reclamo.get("token_reclamo") or not isinstance(reclamo.get("intentos"), int)
                    or reclamo["intentos"] < 1):
                raise RuntimeError("Reclamo de correo inválido.")
            reclamo_encontrado = True
            siguiente = (indice + 1) % len(tipos)
            procesados += 1

            try:
                mensaje = _crear_mensaje(db, config, reclamo, tipo)
            except ErrorConsultaEntrega:
                LOG.error("No se pudieron consultar los detalles de una entrega; se reintentará.")
                _finalizar(db, reclamo, "REINTENTAR", tipo)
                resultados["revision" if reclamo["intentos"] >= 5 else "reintentos"] += 1
                break
            except (KeyError, TypeError, ValueError):
                LOG.warning("No se pudo preparar una notificación; requiere revisión.")
                _finalizar(db, reclamo, "REVISION", tipo)
                resultados["revision"] += 1
                break

            try:
                enviar_correo_smtp(config, mensaje)
            except CorreoEnvioError as error:
                resultado = "REVISION" if error.incierto else "REINTENTAR"
                LOG.warning("Falló un envío SMTP; resultado: %s.", resultado)
                _finalizar(db, reclamo, resultado, tipo)
                resultados["revision" if error.incierto or reclamo["intentos"] >= 5 else "reintentos"] += 1
                break
            _finalizar(db, reclamo, "ENVIADO", tipo)
            resultados["enviados"] += 1
            break
        if not reclamo_encontrado:
            resultados["estado"] = (
                "DESHABILITADO" if estados and all(estado == "DESHABILITADO" for estado in estados)
                else "VACIO"
            )
            return resultados
    resultados["estado"] = "LIMITE"
    return resultados


def main():
    parser = argparse.ArgumentParser(description="Procesar correos pendientes de entregas y movimientos de stock.")
    parser.add_argument("--limite", type=int, default=20, choices=range(1, 101), metavar="1-100")
    parser.add_argument("--proyecto-esperado", help="Referencia exacta del proyecto Supabase permitido.")
    parser.add_argument("--registro", help="Archivo de registro rotativo del procesador.")
    args = parser.parse_args()
    handlers = [RotatingFileHandler(args.registro, maxBytes=1_000_000, backupCount=2, encoding="utf-8")] if args.registro else None
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s: %(message)s", handlers=handlers)
    logging.getLogger("httpx").setLevel(logging.WARNING)
    if args.proyecto_esperado:
        url = urlparse(os.getenv("SUPABASE_URL", ""))
        if url.scheme != "https" or url.hostname != f"{args.proyecto_esperado}.supabase.co" or url.port not in (None, 443):
            raise RuntimeError("La configuración de Supabase no coincide con el proyecto permitido.")
    config = ConfiguracionSMTP.desde_entorno()
    resultado = procesar_lote(SupabaseManager(), config, args.limite)
    LOG.info(
        "Procesamiento terminado: estado=%s enviados=%s reintentos=%s revisión=%s.",
        resultado["estado"], resultado["enviados"], resultado["reintentos"], resultado["revision"],
    )


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        LOG.error("El procesador terminó con error (%s); revisa su configuración y estado.", type(error).__name__)
        sys.exit(1)
