import smtplib
import unittest
from datetime import datetime, timezone
from unittest.mock import call, patch

from correo import (
    ConfiguracionSMTP,
    CorreoDeshabilitadoError,
    CorreoEnvioError,
    DetallePrenda,
    crear_correo_notificacion,
    enviar_correo_smtp,
)


class CorreoTests(unittest.TestCase):
    def setUp(self):
        self.entorno = {
            "SGI_SMTP_ENABLED": "true",
            "SGI_SMTP_HOST": "smtp.example.invalid",
            "SGI_SMTP_USER": "test-user",
            "SGI_SMTP_PASSWORD": "test-password",
            "SGI_SMTP_FROM": "sgi@example.invalid",
        }
        self.config = ConfiguracionSMTP.desde_entorno(self.entorno)

    def crear_mensaje(self, **cambios):
        datos = {
            "remitente": "sgi@example.invalid",
            "destinatario": "prueba@example.invalid",
            "tipo": "entrega",
            "fecha": datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc),
            "sucursal": "Sucursal de prueba",
            "colaborador": "Persona de prueba",
            "detalles": [DetallePrenda("Polera", "M", 2)],
        }
        datos.update(cambios)
        return crear_correo_notificacion(**datos)

    def test_configuration_disabled_by_default_and_rejects_missing_values(self):
        with self.assertRaises(CorreoDeshabilitadoError):
            ConfiguracionSMTP.desde_entorno({})
        with self.assertRaises(ValueError):
            ConfiguracionSMTP.desde_entorno({"SGI_SMTP_ENABLED": "true"})
        with self.assertRaises(ValueError):
            ConfiguracionSMTP.desde_entorno({**self.entorno, "SGI_SMTP_PORT": "70000"})
        self.assertNotIn("test-password", repr(self.config))

    def test_message_escapes_html_and_supports_stock_loss_without_employee(self):
        mensaje = self.crear_mensaje(
            tipo="salida", colaborador=None, motivo="<script>alert(1)</script>",
            movimiento="Merma por desgaste",
            detalles=[DetallePrenda("<prenda>", "M", 1)],
        )
        texto = mensaje.get_body(preferencelist=("plain",)).get_content()
        html = mensaje.get_body(preferencelist=("html",)).get_content()
        self.assertIn("Movimiento: Merma por desgaste", texto)
        self.assertIn("Motivo: <script>alert(1)</script>", texto)
        self.assertIn("<script>alert(1)</script>", texto)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", html)
        self.assertIn("&lt;prenda&gt;", html)
        self.assertNotIn("<script>", html)

    def test_invalid_header_and_missing_required_details_are_rejected(self):
        with self.assertRaises(ValueError):
            self.crear_mensaje(destinatario="a@example.invalid\r\nBcc: other@example.invalid")
        with self.assertRaises(ValueError):
            self.crear_mensaje(detalles=[])
        with self.assertRaises(ValueError):
            self.crear_mensaje(tipo="salida", motivo=" ")
        with self.assertRaises(ValueError):
            self.crear_mensaje(tipo="salida", motivo="Motivo sin tipo")
        with self.assertRaises(ValueError):
            self.crear_mensaje(fecha=datetime(2026, 1, 1))

    @patch("correo.ssl.create_default_context")
    @patch("correo.smtplib.SMTP")
    def test_smtp_requires_starttls_before_login_and_send(self, smtp, ssl_context):
        servidor = smtp.return_value.__enter__.return_value
        servidor.send_message.return_value = {}
        mensaje = self.crear_mensaje()
        enviar_correo_smtp(self.config, mensaje)
        smtp.assert_called_once_with("smtp.example.invalid", 587, timeout=10)
        self.assertEqual(servidor.method_calls, [
            call.ehlo(),
            call.starttls(context=ssl_context.return_value),
            call.ehlo(),
            call.login("test-user", "test-password"),
            call.send_message(mensaje),
        ])

    @patch("correo.smtplib.SMTP")
    def test_tls_failure_does_not_send_and_rejection_is_explicit(self, smtp):
        servidor = smtp.return_value.__enter__.return_value
        servidor.starttls.side_effect = smtplib.SMTPNotSupportedError("STARTTLS not available")
        with self.assertRaises(CorreoEnvioError):
            enviar_correo_smtp(self.config, self.crear_mensaje())
        servidor.login.assert_not_called()
        servidor.send_message.assert_not_called()
        servidor.starttls.side_effect = None
        servidor.send_message.return_value = {"prueba@example.invalid": (550, b"rejected")}
        with self.assertRaises(CorreoEnvioError):
            enviar_correo_smtp(self.config, self.crear_mensaje())

    @patch("correo.smtplib.SMTP")
    def test_network_failure_during_send_is_uncertain(self, smtp):
        servidor = smtp.return_value.__enter__.return_value
        servidor.send_message.side_effect = smtplib.SMTPServerDisconnected("connection lost")
        with self.assertRaises(CorreoEnvioError) as error:
            enviar_correo_smtp(self.config, self.crear_mensaje())
        self.assertTrue(error.exception.incierto)

    @patch("correo.smtplib.SMTP")
    def test_multiple_or_hidden_recipients_are_rejected_before_connection(self, smtp):
        mensaje = self.crear_mensaje()
        mensaje.replace_header("To", "first@example.invalid, second@example.invalid")
        with self.assertRaises(ValueError):
            enviar_correo_smtp(self.config, mensaje)
        smtp.assert_not_called()


if __name__ == "__main__":
    unittest.main()
