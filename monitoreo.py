"""Registro operativo local sin datos de solicitudes ni credenciales."""

import hashlib
import logging
import sqlite3
import threading
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlparse


_LOG = logging.getLogger(__name__)
_OPERACIONES = frozenset({
    "factura", "entrega", "solicitud_anulacion", "salida", "desvinculacion",
    "resolver_anulacion", "transferencia_stock", "transferencia_colaborador",
    "resolver_transferencia", "crear_lotes_transferencia", "resolver_lote_transferencia",
    "solicitar_ajuste", "resolver_ajuste", "correccion_factura",
})


class MonitoreoLocal:
    def __init__(self, directory: Path, supabase_url: str):
        host = urlparse(supabase_url).hostname
        if not host:
            raise ValueError("No se pudo identificar el proyecto para monitoreo.")
        name = hashlib.sha256(host.encode("utf-8")).hexdigest()[:16]
        self.path = Path(directory) / f"monitoreo-{name}.sqlite3"
        self._registro_incompleto = False
        self._lock = threading.Lock()

    @contextmanager
    def _conexion(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        conexion = sqlite3.connect(str(self.path), timeout=5)
        try:
            with conexion:
                conexion.execute("""
                    CREATE TABLE IF NOT EXISTS eventos (
                        fecha TEXT NOT NULL, operacion TEXT NOT NULL, resultado TEXT NOT NULL
                    )
                """)
                conexion.execute("""
                    CREATE TABLE IF NOT EXISTS respaldo_manual (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        fecha_respaldo TEXT NOT NULL, fecha_declaracion TEXT NOT NULL
                    )
                """)
                yield conexion
        finally:
            conexion.close()

    def registrar_operacion(self, operacion: str, resultado: str):
        if operacion not in _OPERACIONES or resultado not in ("exitosa", "rechazada", "fallida"):
            raise ValueError("Evento de monitoreo inválido.")
        ahora = datetime.now(timezone.utc)
        try:
            with self._conexion() as conexion:
                conexion.execute("INSERT INTO eventos VALUES (?, ?, ?)", (ahora.isoformat(), operacion, resultado))
                conexion.execute("DELETE FROM eventos WHERE fecha < ?", ((ahora - timedelta(days=30)).isoformat(),))
        except (OSError, sqlite3.Error):
            with self._lock:
                self._registro_incompleto = True
            _LOG.error("No se pudo registrar un evento operativo; el historial puede estar incompleto.")

    def registrar_respaldo_manual(self, fecha_respaldo: datetime):
        ahora = datetime.now(timezone.utc).isoformat()
        with self._conexion() as conexion:
            conexion.execute(
                "INSERT INTO respaldo_manual (id, fecha_respaldo, fecha_declaracion) VALUES (1, ?, ?) "
                "ON CONFLICT(id) DO UPDATE SET fecha_respaldo = excluded.fecha_respaldo, "
                "fecha_declaracion = excluded.fecha_declaracion",
                (fecha_respaldo.astimezone(timezone.utc).isoformat(), ahora),
            )
        return ahora

    def resumen(self):
        ahora = datetime.now(timezone.utc)
        with self._conexion() as conexion:
            eventos = conexion.execute(
                "SELECT operacion, resultado, count(*) FROM eventos WHERE fecha >= ? "
                "GROUP BY operacion, resultado ORDER BY operacion, resultado",
                ((ahora - timedelta(hours=24)).isoformat(),),
            ).fetchall()
            respaldo = conexion.execute(
                "SELECT fecha_respaldo, fecha_declaracion FROM respaldo_manual WHERE id = 1"
            ).fetchone()
        with self._lock:
            incompleto = self._registro_incompleto
        fecha = respaldo[0] if respaldo else None
        if fecha:
            ultima = datetime.fromisoformat(fecha)
            estado = "atrasado" if ahora - ultima >= timedelta(days=7) else "declarado_vigente"
        else:
            estado = "no_verificado"
        return {
            "eventos_24h": [
                {"operacion": operacion, "resultado": resultado, "cantidad": cantidad}
                for operacion, resultado, cantidad in eventos
            ],
            "registro_incompleto": incompleto,
            "respaldo": {
                "estado": estado, "fecha_respaldo": fecha,
                "ultima_declaracion": respaldo[1] if respaldo else None, "frecuencia_dias": 7,
            },
        }
