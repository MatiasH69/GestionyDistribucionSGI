import unittest
from datetime import datetime, timezone
from io import BytesIO
from unittest.mock import patch

from openpyxl import load_workbook

from correo import DetallePrenda
from reportes import ComprobanteEntrega, crear_comprobantes_entrega_pdf, crear_reporte_entrega_xlsx, resumir_stock_y_facturas


class ResumenEconomicoTests(unittest.TestCase):
    def test_summary_separates_known_missing_and_cancelled_invoices(self):
        sucursal = {"nombre_suc": "Sede"}
        stock = [
            {"id_sucursal": 1, "id_producto": 4, "talla": "M", "cantidad_disponible": 3,
             "sucursal_usuaria": sucursal, "producto_catalogo": {"precio_unitario": "1500.5"}},
            {"id_sucursal": 1, "id_producto": 5, "talla": "L", "cantidad_disponible": 2,
             "sucursal_usuaria": sucursal, "producto_catalogo": {"precio_unitario": 0}},
        ]
        facturas = [
            {"id_factura": 1, "id_sucursal": 1, "sucursal_usuaria": sucursal, "total_impreso": 7000},
            {"id_factura": 2, "id_sucursal": 1, "sucursal_usuaria": sucursal},
            {"id_factura": 3, "id_sucursal": 1, "sucursal_usuaria": sucursal, "total_impreso": 9000},
        ]
        resultado = resumir_stock_y_facturas(stock, facturas, [{"id_factura": 3}])
        self.assertEqual(resultado["totales"], {
            "valor_stock": "4501.5", "unidades_stock": 5, "precios_cero": 1,
            "monto_facturas": "7000", "facturas_con_monto": 1,
            "facturas_sin_monto": 1, "facturas_anuladas": 1,
        })
        self.assertEqual(resultado["sucursales"][0]["nombre"], "Sede")

    def test_summary_flags_duplicate_stock_and_rejects_bad_prices(self):
        fila = {"id_sucursal": 1, "id_producto": 4, "talla": "M", "cantidad_disponible": 1,
                "sucursal_usuaria": {"nombre_suc": "Sede"}, "producto_catalogo": {"precio_unitario": 2}}
        self.assertEqual(resumir_stock_y_facturas([fila, fila], [], [])["stock_duplicados"], 1)
        with self.assertRaises(ValueError):
            resumir_stock_y_facturas([{**fila, "producto_catalogo": {"precio_unitario": None}}], [], [])

    def test_summary_preserves_precision_for_large_values(self):
        base = {"id_sucursal": 1, "talla": "M", "cantidad_disponible": 1,
                "sucursal_usuaria": {"nombre_suc": "Sede"}}
        stock = [
            {**base, "id_producto": 1, "producto_catalogo": {"precio_unitario": "10000000000000000000000000000"}},
            {**base, "id_producto": 2, "producto_catalogo": {"precio_unitario": "1"}},
        ]
        self.assertEqual(resumir_stock_y_facturas(stock, [], [])["totales"]["valor_stock"],
                         "10000000000000000000000000001")


class ReportesEntregaTests(unittest.TestCase):
    def test_pdf_has_a_separate_signed_receipt_for_each_delivery(self):
        fecha = datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc)
        entregas = [
            ComprobanteEntrega(42, fecha, "Sucursal", "Persona Uno", "11111111-1",
                               [DetallePrenda("Polera <azul>", "M", 2)], "Reposicion"),
            ComprobanteEntrega(43, fecha, "Sucursal", "Persona Dos", "22222222-2",
                               [DetallePrenda("Pantalon", "L", 1)]),
        ]
        with patch("reportlab.rl_config.pageCompression", 0):
            pdf = crear_comprobantes_entrega_pdf(entregas)

        self.assertTrue(pdf.startswith(b"%PDF-"))
        self.assertEqual(pdf.count(b"/Type /Page\n"), 2)
        self.assertEqual(pdf.count(b"Firma del trabajador"), 2)
        for texto in (b"Persona Uno", b"Persona Dos", b"11111111-1", b"22222222-2",
                      b"Polera <", b"azul", b"Pantalon", b"Fecha de firma", b"API de un tercero"):
            self.assertIn(texto, pdf)

    def test_pdf_keeps_all_items_and_a_signature_for_long_deliveries(self):
        fecha = datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc)
        detalles = [DetallePrenda(f"Prenda {i}", "M", 1) for i in range(80)]
        entrega = ComprobanteEntrega(42, fecha, "Sucursal", "Persona", "11111111-1", detalles)
        with patch("reportlab.rl_config.pageCompression", 0):
            pdf = crear_comprobantes_entrega_pdf([entrega])

        self.assertGreater(pdf.count(b"/Type /Page\n"), 1)
        self.assertIn(b"Prenda 0", pdf)
        self.assertIn(b"Prenda 79", pdf)
        self.assertEqual(pdf.count(b"Firma del trabajador"), 1)

    def test_pdf_rejects_an_incomplete_receipt(self):
        fecha = datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc)
        with self.assertRaises(ValueError):
            crear_comprobantes_entrega_pdf([])
        with self.assertRaises(ValueError):
            crear_comprobantes_entrega_pdf([
                ComprobanteEntrega(42, fecha, "Sucursal", "Persona", "", [DetallePrenda("Polera", "M", 1)])
            ])

    def test_delivery_report_contains_metadata_and_literal_product_values(self):
        contenido = crear_reporte_entrega_xlsx(
            42,
            datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc),
            "Sucursal de prueba",
            "Persona de prueba",
            [DetallePrenda("=1+1", "M", 2), DetallePrenda("Polera", "S", 1)],
        )
        libro = load_workbook(BytesIO(contenido), data_only=False)
        hoja = libro["Entrega"]

        self.assertEqual(
            [celda.value for celda in hoja[1]],
            ["ID entrega", "Fecha", "Sucursal", "Colaborador", "Producto", "Talla", "Cantidad"],
        )
        self.assertEqual(
            [celda.value for celda in hoja[2]],
            [42, "2026-11-24T12:00+00:00", "Sucursal de prueba", "Persona de prueba", "=1+1", "M", 2],
        )
        self.assertEqual(hoja["E2"].data_type, "s")
        self.assertEqual(hoja.freeze_panes, "A2")
        self.assertEqual(hoja.auto_filter.ref, "A1:G3")

    def test_report_rejects_missing_or_invalid_delivery_details(self):
        fecha = datetime(2026, 11, 24, 12, 0, tzinfo=timezone.utc)
        with self.assertRaises(ValueError):
            crear_reporte_entrega_xlsx(0, fecha, "Sucursal", "Persona", [DetallePrenda("Polera", "M", 1)])
        with self.assertRaises(ValueError):
            crear_reporte_entrega_xlsx(42, fecha, "Sucursal", "Persona", [])
        with self.assertRaises(ValueError):
            crear_reporte_entrega_xlsx(42, fecha, "Sucursal", "Persona", [DetallePrenda("Polera", "M", 0)])


if __name__ == "__main__":
    unittest.main()
