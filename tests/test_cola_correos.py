import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from correo import ConfiguracionSMTP, CorreoEnvioError
from tools.procesar_correos_entregas import main, procesar_lote


class ColaCorreosTests(unittest.TestCase):
    def setUp(self):
        self.db = Mock()
        self.config = ConfiguracionSMTP("smtp.example.invalid", 587, "user", "password", "sgi@example.invalid")
        self.reclamo = {
            "estado": "ENVIANDO", "id": 1, "token_reclamo": "token-prueba",
            "id_entrega": 9, "intentos": 1, "destinatario": "prueba@example.invalid",
            "sucursal": "Prueba", "colaborador": "Persona ficticia",
            "fecha_entrega": "2026-01-01T12:00:00+00:00",
        }
        self.finalizaciones = []
        self.reclamos = [self.reclamo, {"estado": "VACIO"}]
        self.reclamos_salidas = [{"estado": "DESHABILITADO"}]

        def rpc(nombre, parametros):
            if nombre == "reclamar_correo_entrega":
                datos = self.reclamos.pop(0) if self.reclamos else {"estado": "VACIO"}
                return Mock(execute=Mock(return_value=SimpleNamespace(data=datos)))
            if nombre == "reclamar_correo_salida":
                datos = self.reclamos_salidas.pop(0) if self.reclamos_salidas else {"estado": "VACIO"}
                return Mock(execute=Mock(return_value=SimpleNamespace(data=datos)))
            self.finalizaciones.append({**parametros, "funcion": nombre})
            return Mock(execute=Mock(return_value=SimpleNamespace(data=None)))

        self.db.client.rpc.side_effect = rpc
        self.db.client.table.return_value.select.return_value.eq.return_value.execute.return_value = SimpleNamespace(
            data=[{"producto_catalogo": {"nombre_item": "Prenda"}, "talla": "M", "cantidad": 1}]
        )

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_success_completes_each_claim_once(self, enviar):
        resultado = procesar_lote(self.db, self.config)
        self.assertEqual(resultado["enviados"], 1)
        self.assertEqual(self.finalizaciones[0]["p_resultado"], "ENVIADO")
        enviar.assert_called_once()
        adjunto = next(enviar.call_args.args[1].iter_attachments())
        self.assertEqual(adjunto.get_content_type(), "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
        self.assertEqual(adjunto.get_filename(), "entrega-9.xlsx")

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_uncertain_smtp_failure_requires_manual_review(self, enviar):
        enviar.side_effect = CorreoEnvioError("network", incierto=True)
        with self.assertLogs("tools.procesar_correos_entregas", level="WARNING"):
            resultado = procesar_lote(self.db, self.config)
        self.assertEqual(resultado["revision"], 1)
        self.assertEqual(self.finalizaciones[0]["p_resultado"], "REVISION")

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_safe_pre_send_failure_retries_but_fifth_attempt_requires_review(self, enviar):
        enviar.side_effect = CorreoEnvioError("network", incierto=False)
        with self.assertLogs("tools.procesar_correos_entregas", level="WARNING"):
            resultado = procesar_lote(self.db, self.config)
        self.assertEqual(resultado["reintentos"], 1)
        self.assertEqual(self.finalizaciones[0]["p_resultado"], "REINTENTAR")
        self.reclamo["intentos"] = 5
        self.reclamos = [self.reclamo, {"estado": "VACIO"}]
        with self.assertLogs("tools.procesar_correos_entregas", level="WARNING"):
            resultado = procesar_lote(self.db, self.config)
        self.assertEqual(resultado["revision"], 1)
        self.assertEqual(self.finalizaciones[-1]["p_resultado"], "REINTENTAR")

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_invalid_destination_goes_to_review_without_sending(self, enviar):
        self.reclamo["destinatario"] = "invalid"
        with self.assertLogs("tools.procesar_correos_entregas", level="WARNING"):
            resultado = procesar_lote(self.db, self.config)
        self.assertEqual(resultado["revision"], 1)
        self.assertEqual(self.finalizaciones[0]["p_resultado"], "REVISION")
        enviar.assert_not_called()

    def test_disabled_queue_does_not_claim_or_send(self):
        self.reclamos = [{"estado": "DESHABILITADO"}]
        self.reclamos_salidas = [{"estado": "DESHABILITADO"}]
        self.assertEqual(procesar_lote(self.db, self.config)["estado"], "DESHABILITADO")
        self.assertEqual(self.finalizaciones, [])

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_outflow_notification_uses_movement_and_reason_without_database_detail_lookup(self, enviar):
        self.reclamos = [{"estado": "VACIO"}]
        self.reclamos_salidas = [{
            "estado": "ENVIANDO", "id": 8, "token_reclamo": "token-salida",
            "id_salida": 12, "intentos": 1, "destinatario": "prueba@example.invalid",
            "sucursal": "Sucursal de prueba", "colaborador": "Persona ficticia",
            "fecha_salida": "2026-01-01T12:00:00+00:00", "movimiento": "Merma por desgaste",
            "motivo": "Desgaste registrado en prueba", "prenda": "Polera", "talla": "M", "cantidad": 2,
        }, {"estado": "VACIO"}]

        resultado = procesar_lote(self.db, self.config)

        self.assertEqual(resultado["enviados"], 1)
        self.assertEqual(self.finalizaciones[0]["funcion"], "finalizar_correo_salida")
        mensaje = enviar.call_args.args[1]
        texto = mensaje.get_body(preferencelist=("plain",)).get_content()
        self.assertIn("Movimiento: Merma por desgaste", texto)
        self.assertIn("Motivo: Desgaste registrado en prueba", texto)
        self.db.client.table.assert_not_called()

    @patch("tools.procesar_correos_entregas.enviar_correo_smtp")
    def test_uncertain_outflow_send_is_left_for_manual_review(self, enviar):
        self.reclamos = [{"estado": "VACIO"}]
        self.reclamos_salidas = [{
            "estado": "ENVIANDO", "id": 8, "token_reclamo": "token-salida",
            "id_salida": 12, "intentos": 1, "destinatario": "prueba@example.invalid",
            "sucursal": "Sucursal de prueba", "colaborador": None,
            "fecha_salida": "2026-01-01T12:00:00+00:00", "movimiento": "Merma por desgaste",
            "motivo": "Prueba", "prenda": "Polera", "talla": "M", "cantidad": 1,
        }]
        enviar.side_effect = CorreoEnvioError("network", incierto=True)

        with self.assertLogs("tools.procesar_correos_entregas", level="WARNING"):
            resultado = procesar_lote(self.db, self.config)

        self.assertEqual(resultado["revision"], 1)
        self.assertEqual(self.finalizaciones[0]["funcion"], "finalizar_correo_salida")
        self.assertEqual(self.finalizaciones[0]["p_resultado"], "REVISION")

    @patch("tools.procesar_correos_entregas.SupabaseManager")
    @patch("tools.procesar_correos_entregas.ConfiguracionSMTP.desde_entorno")
    def test_scheduled_processor_rejects_another_project_before_smtp(self, config, manager):
        with patch.dict("os.environ", {"SUPABASE_URL": "https://otro.supabase.co"}), \
             patch("sys.argv", ["processor", "--proyecto-esperado", "opoaowhlbegdykdteaty"]):
            with self.assertRaises(RuntimeError):
                main()
        config.assert_not_called()
        manager.assert_not_called()


if __name__ == "__main__":
    unittest.main()
