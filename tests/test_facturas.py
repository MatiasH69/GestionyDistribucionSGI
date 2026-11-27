import base64
import unittest

from facturas import MAX_COMPROBANTE_BYTES, normalizar_rut, validar_comprobante


class ValidacionFacturaTests(unittest.TestCase):
    def test_rut_accepts_valid_formats_and_normalizes_them(self):
        self.assertEqual(normalizar_rut("12.345.678-5"), "12345678-5")
        self.assertEqual(normalizar_rut("12345678-5"), "12345678-5")
        self.assertEqual(normalizar_rut("6-k"), "6-K")

    def test_rut_rejects_bad_checksum_and_format(self):
        for value in ("12.345.678-9", "12..345.678-5", "0-0", "12345678"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                normalizar_rut(value)

    def test_attachment_uses_bytes_not_filename_to_identify_type(self):
        for content, mime in ((b"%PDF-1.7\n", "application/pdf"),
                              (b"\xff\xd8\xff\x00", "image/jpeg"),
                              (b"\x89PNG\r\n\x1a\n", "image/png")):
            with self.subTest(mime=mime):
                self.assertEqual(validar_comprobante(base64.b64encode(content).decode()).tipo, mime)
        with self.assertRaises(ValueError):
            validar_comprobante(base64.b64encode(b"not an invoice").decode())
        with self.assertRaises(ValueError):
            validar_comprobante("%%%")

    def test_attachment_size_limit_in_bytes(self):
        valid = b"%PDF-" + b"x" * (MAX_COMPROBANTE_BYTES - 5)
        self.assertEqual(len(validar_comprobante(base64.b64encode(valid).decode()).contenido), MAX_COMPROBANTE_BYTES)
        with self.assertRaises(ValueError):
            validar_comprobante(base64.b64encode(valid + b"x").decode())


if __name__ == "__main__":
    unittest.main()
