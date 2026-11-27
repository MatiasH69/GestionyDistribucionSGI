import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from monitoreo import MonitoreoLocal


class MonitoreoTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.monitor = MonitoreoLocal(Path(self.temp.name), "https://test.example")

    def test_events_are_aggregated_and_scoped_to_project(self):
        self.monitor.registrar_operacion("entrega", "fallida")
        self.monitor.registrar_operacion("entrega", "fallida")
        self.monitor.registrar_operacion("factura", "rechazada")
        resumen = self.monitor.resumen()
        self.assertEqual(resumen["eventos_24h"], [
            {"operacion": "entrega", "resultado": "fallida", "cantidad": 2},
            {"operacion": "factura", "resultado": "rechazada", "cantidad": 1},
        ])
        self.assertEqual(resumen["respaldo"]["estado"], "no_verificado")
        reiniciado = MonitoreoLocal(Path(self.temp.name), "https://test.example")
        self.assertEqual(reiniciado.resumen()["eventos_24h"], resumen["eventos_24h"])
        otro = MonitoreoLocal(Path(self.temp.name), "https://other.example")
        self.assertEqual(otro.resumen()["eventos_24h"], [])

    def test_backup_age_uses_declared_creation_not_confirmation_time(self):
        self.monitor.registrar_respaldo_manual(datetime.now(timezone.utc) - timedelta(days=7))
        resumen = self.monitor.resumen()
        self.assertEqual(resumen["respaldo"]["estado"], "atrasado")
        self.assertIsNotNone(resumen["respaldo"]["ultima_declaracion"])
        self.monitor.registrar_respaldo_manual(datetime.now(timezone.utc) - timedelta(days=1))
        self.assertEqual(self.monitor.resumen()["respaldo"]["estado"], "declarado_vigente")

    def test_failed_record_is_not_silently_reported_as_complete(self):
        self.monitor.path = Path(self.temp.name) / "missing-parent-file" / "monitor.sqlite3"
        self.monitor.path.parent.write_text("not a directory")
        with self.assertLogs("monitoreo", level="ERROR"):
            self.monitor.registrar_operacion("entrega", "fallida")
        self.monitor.path.parent.unlink()
        self.assertTrue(self.monitor.resumen()["registro_incompleto"])

    def test_invalid_operation_cannot_write_private_values(self):
        with self.assertRaises(ValueError):
            self.monitor.registrar_operacion("secret-user-data", "fallida")
        self.assertFalse(self.monitor.path.exists())


if __name__ == "__main__":
    unittest.main()
