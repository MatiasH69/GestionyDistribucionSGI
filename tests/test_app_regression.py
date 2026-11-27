import os
import base64
import hashlib
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

import httpx
from fastapi.testclient import TestClient


_test_environment = {
    name: os.environ.get(name)
    for name in (
        "SUPABASE_URL",
        "SUPABASE_KEY",
        "SUPABASE_SERVICE_ROLE_KEY",
    )
}
os.environ.update(
    {
        "SUPABASE_URL": "https://example.supabase.co",
        "SUPABASE_KEY": "test-anon-key",
        "SUPABASE_SERVICE_ROLE_KEY": "test-service-role-key",
    }
)

with patch("database.create_client", return_value=Mock()):
    import main as app_module

for _name, _value in _test_environment.items():
    if _value is None:
        os.environ.pop(_name, None)
    else:
        os.environ[_name] = _value


class AppRegressionTests(unittest.TestCase):
    idempotency_key = "08f2d72c-9acd-44fb-b07a-168f915dc34c"

    def setUp(self):
        self.client = TestClient(app_module.app)
        patcher = patch.object(app_module, "monitor_operativo")
        self.monitor = patcher.start()
        self.addCleanup(patcher.stop)
        app_module.db.client.table.reset_mock()
        app_module.db.verificar_token = Mock()
        app_module.db.login_user = Mock()
        self.query = Mock()
        self.query.select.return_value = self.query
        self.query.eq.return_value = self.query
        self.query.in_.return_value = self.query
        self.query.or_.return_value = self.query
        self.query.order.return_value = self.query
        self.query.range.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[])
        app_module.db.client.table.return_value = self.query
        self.rpc = Mock()
        self.rpc.execute.return_value = SimpleNamespace(
            data={"status": "success", "id_entrega": 23}
        )
        app_module.db.client.rpc = Mock(return_value=self.rpc)

    def authorize_as(self, role="usuario", branch_id=7):
        app_module.db.verificar_token.return_value = {
            "id_suc": branch_id,
            "id_usuario": "test-user-id",
            "rol": role,
            "estado": True,
        }
        return {
            "Authorization": "Bearer test-access-token",
            "Idempotency-Key": self.idempotency_key,
        }

    def assert_idempotent_call(self, operation, arguments):
        app_module.db.client.rpc.assert_called_once()
        nombre, parametros = app_module.db.client.rpc.call_args.args
        self.assertEqual(nombre, "ejecutar_operacion_idempotente")
        self.assertEqual(parametros["p_idempotency_key"], self.idempotency_key)
        self.assertEqual(parametros["p_id_usuario"], "test-user-id")
        self.assertEqual(parametros["p_operacion"], operation)
        self.assertEqual(parametros["p_argumentos"], arguments)
        self.assertRegex(parametros["p_request_hash"], r"^[0-9a-f]{64}$")

    def test_pages_and_static_assets_are_available(self):
        for path in ("/", "/login", "/dashboard", "/superadmin", "/docs", "/images/icono.svg"):
            with self.subTest(path=path):
                response = self.client.get(path)
                self.assertEqual(response.status_code, 200)

    def test_protected_apis_reject_requests_without_a_token(self):
        for path in (
            "/api/superadmin/sucursales",
            "/api/sucursal/productos-catalogo",
            "/api/sucursal/salidas-historial/7",
            "/api/busqueda-global?q=uniforme",
        ):
            with self.subTest(path=path):
                response = self.client.get(path)
                self.assertEqual(response.status_code, 401)

    def test_critical_mutation_requires_a_valid_idempotency_key(self):
        body = {
            "correlativo_factura": 20261114,
            "rut_proveedor": "TEST-123",
            "nombre_proveedor": "Proveedor ficticio",
            "id_sucursal": 7,
            "items": [{"id_producto": 5, "talla": "M", "cantidad": 1}],
        }

        missing_key_headers = self.authorize_as(role="admin", branch_id=7)
        missing_key_headers.pop("Idempotency-Key")
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=missing_key_headers,
            json=body,
        )
        self.assertEqual(response.status_code, 428)
        app_module.db.client.rpc.assert_not_called()

        invalid_key_headers = self.authorize_as(role="admin", branch_id=7)
        invalid_key_headers["Idempotency-Key"] = "not-a-uuid"
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=invalid_key_headers,
            json=body,
        )
        self.assertEqual(response.status_code, 400)
        app_module.db.client.rpc.assert_not_called()

    def test_idempotency_conflict_is_returned_as_http_409(self):
        self.rpc.execute.return_value = SimpleNamespace(
            data={
                "_idempotency_conflict": True,
                "message": "La clave de operación ya fue utilizada para otra solicitud.",
            }
        )

        response = self.client.post(
            "/api/sucursal/solicitar-anulacion",
            headers=self.authorize_as(branch_id=7),
            json={"id_factura": 18, "motivo": "Error de digitación"},
        )

        self.assertEqual(response.status_code, 409)
        self.assertIn("clave de operación", response.json()["detail"])

    def test_retry_reuses_key_and_request_hash(self):
        body = {
            "id_factura": 18,
            "motivo": "Error de digitación",
        }
        headers = self.authorize_as(branch_id=7)

        first_response = self.client.post(
            "/api/sucursal/solicitar-anulacion",
            headers=headers,
            json=body,
        )
        first_call = app_module.db.client.rpc.call_args.args[1]
        app_module.db.client.rpc.reset_mock()
        second_response = self.client.post(
            "/api/sucursal/solicitar-anulacion",
            headers=headers,
            json=body,
        )
        second_call = app_module.db.client.rpc.call_args.args[1]

        self.assertEqual(first_response.status_code, 200)
        self.assertEqual(second_response.status_code, 200)
        self.assertEqual(first_call["p_idempotency_key"], second_call["p_idempotency_key"])
        self.assertEqual(first_call["p_request_hash"], second_call["p_request_hash"])

    def test_dashboard_contains_stock_movement_history(self):
        response = self.client.get("/dashboard")

        self.assertEqual(response.status_code, 200)
        self.assertIn("Historial de salidas, mermas y devoluciones", response.text)

    def test_conciliacion_branch_scope_and_pagination(self):
        self.rpc.execute.return_value = SimpleNamespace(data=[
            {"id_producto": 1, "movimientos": {}},
            {"id_producto": 2, "movimientos": {}},
        ])
        headers = self.authorize_as(branch_id=7)
        response = self.client.get("/api/sucursal/7/conciliacion-inventario?offset=20&limit=1", headers=headers)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {
            "items": [{"id_producto": 1, "movimientos": {}}],
            "offset": 20, "limit": 1, "has_more": True,
        })
        app_module.db.client.rpc.assert_called_once_with("reporte_conciliacion_inventario", {
            "p_id_sucursal": 7, "p_offset": 20, "p_limit": 2,
        })
        app_module.db.client.rpc.reset_mock()
        self.assertEqual(self.client.get("/api/sucursal/8/conciliacion-inventario", headers=headers).status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_conciliacion_admin_only_and_invalid_response(self):
        headers = self.authorize_as()
        self.assertEqual(self.client.get("/api/superadmin/conciliacion-inventario", headers=headers).status_code, 403)
        app_module.db.client.rpc.assert_not_called()
        headers = self.authorize_as(role="admin")
        self.rpc.execute.return_value = SimpleNamespace(data=[])
        self.assertEqual(self.client.get("/api/superadmin/conciliacion-inventario", headers=headers).status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("reporte_conciliacion_inventario", {
            "p_id_sucursal": None, "p_offset": 0, "p_limit": 21,
        })
        self.rpc.execute.return_value = SimpleNamespace(data=None)
        self.assertEqual(self.client.get("/api/superadmin/conciliacion-inventario", headers=headers).status_code, 500)

    def test_conciliacion_views_and_static_script(self):
        for path in ("/dashboard", "/superadmin"):
            with self.subTest(path=path):
                response = self.client.get(path)
                self.assertIn('id="view-conciliacion"', response.text)
                self.assertIn('/static/conciliacion.js', response.text)
        self.assertEqual(self.client.get("/static/conciliacion.js").status_code, 200)

    def test_saldo_conciliacion_disabled_and_branch_authorization(self):
        headers = self.authorize_as(branch_id=7)
        with patch.dict(os.environ, {
            "SGI_CONTEOS_INICIALES_ENABLED": "true",
            "SGI_CONCILIACION_SALDOS_ENABLED": "false",
        }):
            self.assertEqual(self.client.get(
                "/api/sucursal/7/conteos-iniciales/42/saldo", headers=headers
            ).status_code, 503)
            self.assertEqual(self.client.get(
                "/api/sucursal/8/conteos-iniciales/42/saldo", headers=headers
            ).status_code, 403)
            self.assertEqual(self.client.get(
                "/api/superadmin/conteos-iniciales/42/saldo", headers=headers
            ).status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    @patch.dict(os.environ, {
        "SGI_CONTEOS_INICIALES_ENABLED": "true",
        "SGI_CONCILIACION_SALDOS_ENABLED": "true",
    })
    def test_saldo_conciliacion_rpc_scopes_count_and_preserves_state(self):
        headers = self.authorize_as(branch_id=7)
        saldo = {"id_conteo": 42, "saldo": {"estado": "CAMBIOS_NO_CLASIFICADOS"}}
        self.rpc.execute.return_value = SimpleNamespace(data=saldo)
        response = self.client.get("/api/sucursal/7/conteos-iniciales/42/saldo", headers=headers)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), saldo)
        app_module.db.client.rpc.assert_called_once_with("reporte_saldo_conciliacion", {
            "p_id": 42, "p_sucursal": 7,
        })
        app_module.db.client.rpc.reset_mock()
        self.rpc.execute.return_value = SimpleNamespace(data=None)
        self.assertEqual(self.client.get(
            "/api/sucursal/7/conteos-iniciales/43/saldo", headers=headers
        ).status_code, 404)
        app_module.db.client.rpc.assert_called_once_with("reporte_saldo_conciliacion", {
            "p_id": 43, "p_sucursal": 7,
        })
        app_module.db.client.rpc.reset_mock()
        self.rpc.execute.return_value = SimpleNamespace(data=saldo)
        self.assertEqual(self.client.get(
            "/api/superadmin/conteos-iniciales/42/saldo",
            headers=self.authorize_as(role="admin"),
        ).status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("reporte_saldo_conciliacion", {
            "p_id": 42, "p_sucursal": None,
        })

    @patch.dict(os.environ, {
        "SGI_CONTEOS_INICIALES_ENABLED": "true",
        "SGI_CONCILIACION_SALDOS_ENABLED": "true",
    })
    def test_saldo_conciliacion_rejects_invalid_response(self):
        self.rpc.execute.return_value = SimpleNamespace(data={
            "id_conteo": 42, "saldo": {"estado": "DESCONOCIDO"},
        })
        response = self.client.get(
            "/api/sucursal/7/conteos-iniciales/42/saldo",
            headers=self.authorize_as(branch_id=7),
        )
        self.assertEqual(response.status_code, 500)

    def test_monitoreo_requires_admin_and_reports_storage_failure(self):
        headers = self.authorize_as()
        self.assertEqual(self.client.get("/api/superadmin/monitoreo", headers=headers).status_code, 403)
        self.monitor.resumen.assert_not_called()
        headers = self.authorize_as(role="admin")
        self.monitor.resumen.return_value = {"eventos_24h": [], "registro_incompleto": False, "respaldo": {}}
        storage = app_module.db.client.storage.from_.return_value
        storage.list.side_effect = RuntimeError("sensitive credentials must not appear")
        try:
            response = self.client.get("/api/superadmin/monitoreo", headers=headers)
        finally:
            storage.list.side_effect = None
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["storage"]["estado"], "lectura_no_disponible")
        self.assertNotIn("sensitive", response.text)

    def test_monitoreo_backup_declaration_validates_admin_and_date(self):
        url = "/api/superadmin/monitoreo/respaldo-verificado"
        headers = self.authorize_as()
        self.assertEqual(self.client.post(url, headers=headers, json={"fecha_respaldo": "2026-01-01T00:00:00Z"}).status_code, 403)
        headers = self.authorize_as(role="admin")
        self.assertEqual(self.client.post(url, headers=headers, json={"fecha_respaldo": "2999-01-01T00:00:00Z"}).status_code, 422)
        self.assertEqual(self.client.post(url, headers=headers, json={"fecha_respaldo": "2026-01-01T00:00:00"}).status_code, 422)
        self.monitor.registrar_respaldo_manual.assert_not_called()
        self.monitor.registrar_respaldo_manual.return_value = "2026-01-02T00:00:00+00:00"
        response = self.client.post(url, headers=headers, json={"fecha_respaldo": "2026-01-01T00:00:00Z"})
        self.assertEqual(response.status_code, 200)
        self.monitor.registrar_respaldo_manual.assert_called_once()

    def test_monitoring_records_operation_failure_without_request_details(self):
        self.rpc.execute.side_effect = RuntimeError("sensitive value")
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=self.authorize_as(branch_id=7),
            json={"correlativo_factura": 5, "rut_proveedor": "TEST", "nombre_proveedor": "TEST",
                  "id_sucursal": 7, "items": [{"id_producto": 5, "talla": "M", "cantidad": 1}]},
        )
        self.assertEqual(response.status_code, 400)
        self.monitor.registrar_operacion.assert_called_once_with("factura", "fallida")

    def test_delivery_mail_queue_is_admin_only_and_disabled_by_default(self):
        headers = self.authorize_as()
        self.assertEqual(self.client.get("/api/superadmin/correos-entregas", headers=headers).status_code, 403)
        headers = self.authorize_as(role="admin")
        with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "false"}):
            response = self.client.get("/api/superadmin/correos-entregas", headers=headers)
        self.assertEqual(response.json(), {"disponible": False})
        app_module.db.client.table.assert_not_called()

    def test_delivery_mail_queue_does_not_expose_addresses(self):
        headers = self.authorize_as(role="admin")
        config = Mock()
        config.select.return_value.eq.return_value.execute.return_value = SimpleNamespace(
            data=[{"capturar_entregas": True}]
        )
        cola = self.query
        cola.execute.return_value = SimpleNamespace(data=[{
            "id": 9, "id_entrega": 2, "estado": "REVISION", "destinatario_tipo": "colaborador",
            "intentos": 1, "fecha_actualizacion": "2026-01-01T00:00:00Z",
        }])
        app_module.db.client.table.side_effect = lambda name: config if name == "configuracion_correo" else cola
        try:
            with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
                response = self.client.get("/api/superadmin/correos-entregas", headers=headers)
        finally:
            app_module.db.client.table.side_effect = None
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["items"][0]["estado"], "REVISION")
        self.assertNotIn("destinatario,", cola.select.call_args.args[0])

    def test_delivery_mail_queue_paginates_pending_items(self):
        headers = self.authorize_as(role="admin")
        config = Mock()
        config.select.return_value.eq.return_value.execute.return_value = SimpleNamespace(
            data=[{"capturar_entregas": False}]
        )
        self.query.execute.return_value = SimpleNamespace(data=[{"id": 3}, {"id": 2}])
        app_module.db.client.table.side_effect = lambda name: config if name == "configuracion_correo" else self.query
        try:
            with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
                response = self.client.get("/api/superadmin/correos-entregas?offset=10&limit=1", headers=headers)
        finally:
            app_module.db.client.table.side_effect = None
        self.assertEqual(response.json()["items"], [{"id": 3}])
        self.assertTrue(response.json()["has_more"])
        self.query.range.assert_called_once_with(10, 11)

    def test_delivery_mail_resolution_requires_admin_and_enabled_monitoring(self):
        body = {"version": 1, "accion": "REINTENTAR"}
        headers = self.authorize_as()
        self.assertEqual(self.client.post("/api/superadmin/correos-entregas/1/resolver", json=body, headers=headers).status_code, 403)
        headers = self.authorize_as(role="admin")
        with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "false"}):
            self.assertEqual(self.client.post("/api/superadmin/correos-entregas/1/resolver", json=body, headers=headers).status_code, 503)
        app_module.db.client.rpc.assert_not_called()

    def test_delivery_mail_resolution_validates_and_passes_version_and_actor(self):
        headers = self.authorize_as(role="admin")
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "success"})
        with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
            invalid = self.client.post("/api/superadmin/correos-entregas/3/resolver", json={
                "version": 2, "accion": "CORREGIR_DESTINATARIO", "destinatario": "invalid",
            }, headers=headers)
            self.assertEqual(invalid.status_code, 422)
            app_module.db.client.rpc.assert_not_called()
            response = self.client.post("/api/superadmin/correos-entregas/3/resolver", json={
                "version": 2, "accion": "CORREGIR_DESTINATARIO", "destinatario": "test@example.invalid",
            }, headers=headers)
        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("resolver_correo_entrega", {
            "p_id": 3, "p_version": 2, "p_id_usuario": "test-user-id",
            "p_accion": "CORREGIR_DESTINATARIO", "p_destinatario": "test@example.invalid",
        })

    def test_delivery_mail_resolution_reports_stale_version(self):
        headers = self.authorize_as(role="admin")
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "conflict"})
        with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
            response = self.client.post("/api/superadmin/correos-entregas/3/resolver", json={
                "version": 1, "accion": "REINTENTAR",
            }, headers=headers)
        self.assertEqual(response.status_code, 409)

    def test_outflow_mail_queue_is_admin_only_and_does_not_expose_addresses(self):
        headers = self.authorize_as()
        self.assertEqual(self.client.get("/api/superadmin/correos-salidas", headers=headers).status_code, 403)
        headers = self.authorize_as(role="admin")
        config = Mock()
        config.select.return_value.eq.return_value.execute.return_value = SimpleNamespace(
            data=[{"capturar_salidas": False}]
        )
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id": 5, "id_salida": 8, "destinatario_tipo": "colaborador", "estado": "REVISION",
            "intentos": 1, "fecha_actualizacion": "2026-01-01T00:00:00Z", "version": 2,
        }])
        app_module.db.client.table.side_effect = lambda name: config if name == "configuracion_correo" else self.query
        try:
            with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
                response = self.client.get("/api/superadmin/correos-salidas", headers=headers)
        finally:
            app_module.db.client.table.side_effect = None
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["items"][0]["id_salida"], 8)
        self.assertNotIn("destinatario,", self.query.select.call_args.args[0])

    def test_outflow_mail_resolution_validates_and_passes_admin_actor(self):
        headers = self.authorize_as(role="admin")
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "success"})
        with patch.dict(os.environ, {"SGI_MONITOREAR_COLA_CORREO": "true"}):
            invalid = self.client.post("/api/superadmin/correos-salidas/4/resolver", json={
                "version": 3, "accion": "CORREGIR_DESTINATARIO", "destinatario": "invalid",
            }, headers=headers)
            self.assertEqual(invalid.status_code, 422)
            app_module.db.client.rpc.assert_not_called()
            response = self.client.post("/api/superadmin/correos-salidas/4/resolver", json={
                "version": 3, "accion": "REINTENTAR",
            }, headers=headers)
        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("resolver_correo_salida", {
            "p_id": 4, "p_version": 3, "p_id_usuario": "test-user-id",
            "p_accion": "REINTENTAR", "p_destinatario": None,
        })

    def test_both_dashboards_expose_global_search(self):
        for path in ("/dashboard", "/superadmin"):
            with self.subTest(path=path):
                response = self.client.get(path)
                self.assertEqual(response.status_code, 200)
                self.assertIn('id="view-busqueda"', response.text)
                self.assertIn("/api/busqueda-global?", response.text)

    def test_global_search_limits_regular_user_to_own_branch(self):
        response = self.client.get(
            "/api/busqueda-global?q=proveedor&tipo=facturas&id_sucursal=8",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        app_module.db.client.table.assert_called_once_with("factura_ingreso")
        self.query.eq.assert_called_once_with("id_sucursal", 7)
        self.query.or_.assert_called_once()
        self.query.range.assert_called_once_with(0, 20)

    def test_global_search_limits_transfer_requests_to_either_involved_branch(self):
        response = self.client.get(
            "/api/busqueda-global?q=pendiente&tipo=traspasos",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            self.query.eq.call_args_list,
            [
                call("id_sucursal_origen", 7),
                call("id_sucursal_destino", 7),
            ] * 3,
        )
        self.assertEqual(app_module.db.client.table.call_count, 6)

    def test_global_search_is_unrestricted_for_admin(self):
        response = self.client.get(
            "/api/busqueda-global?q=proveedor&tipo=facturas",
            headers=self.authorize_as(role="admin"),
        )

        self.assertEqual(response.status_code, 200)
        app_module.db.client.table.assert_called_once_with("factura_ingreso")
        self.query.eq.assert_not_called()

    def test_global_search_returns_normalized_paged_results(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[
                {
                    "id_colaborador": 42,
                    "nombre": "Ana",
                    "apellido": "Prueba",
                    "rut": "12345678-9",
                    "activo": True,
                    "fecha_registro": "2026-01-02T10:00:00+00:00",
                    "id_sucursal": 7,
                    "sucursal_usuaria": {"nombre_suc": "Sede de prueba"},
                },
                {
                    "id_colaborador": 43,
                    "nombre": "Bruno",
                    "apellido": "Prueba",
                    "rut": "98765432-1",
                    "activo": False,
                    "fecha_registro": "2026-01-01T10:00:00+00:00",
                    "id_sucursal": 7,
                    "sucursal_usuaria": {"nombre_suc": "Sede de prueba"},
                },
            ]
        )

        response = self.client.get(
            "/api/busqueda-global?q=prueba&tipo=colaboradores&limit=1",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "items": [
                    {
                        "tipo": "Colaborador",
                        "id": 42,
                        "fecha": "2026-01-02T10:00:00+00:00",
                        "titulo": "Ana Prueba",
                        "detalle": "12345678-9",
                        "estado": "Activo",
                        "sucursal": "Sede de prueba",
                    }
                ],
                "offset": 0,
                "limit": 1,
                "has_more": True,
            },
        )
        self.query.range.assert_called_once_with(0, 1)

    def test_global_search_merges_categories_before_pagination(self):
        self.query.execute.side_effect = [
            SimpleNamespace(data=[{
                "id_colaborador": 42,
                "nombre": "Ana",
                "apellido": "Prueba",
                "rut": "12345678-9",
                "activo": True,
                "fecha_registro": "2026-01-03T10:00:00+00:00",
                "id_sucursal": 7,
                "sucursal_usuaria": {"nombre_suc": "Sede de prueba"},
            }]),
            SimpleNamespace(data=[{
                "id_factura": 8,
                "correlativo_factura": 4512,
                "rut_proveedor": "11111111-1",
                "nombre_proveedor": "Proveedor de prueba",
                "fecha_ingreso": "2026-01-02T10:00:00+00:00",
                "id_sucursal": 7,
                "sucursal_usuaria": {"nombre_suc": "Sede de prueba"},
            }]),
            *[SimpleNamespace(data=[]) for _ in range(9)],
        ]

        response = self.client.get(
            "/api/busqueda-global?q=prueba&limit=1",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual([item["tipo"] for item in response.json()["items"]], ["Colaborador"])
        self.assertTrue(response.json()["has_more"])
        self.assertEqual(self.query.execute.call_count, 11)

    def test_global_search_sanitizes_filter_syntax_from_query(self):
        response = self.client.get(
            "/api/busqueda-global?q=ana%2Cestado&tipo=colaboradores",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        filter_expression = self.query.or_.call_args.args[0]
        self.assertIn("nombre.ilike.%ana estado%", filter_expression)
        self.assertNotIn("ana,estado", filter_expression)

    def test_global_search_rejects_query_without_valid_characters(self):
        response = self.client.get(
            "/api/busqueda-global?q=%25%25",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.table.assert_not_called()

    def test_user_can_read_own_branch(self):
        response = self.client.get(
            "/api/sucursal/colaboradores/7",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), [])
        app_module.db.client.table.assert_called_once_with("colaborador")
        self.assertEqual(
            self.query.eq.call_args_list,
            [call("id_sucursal", 7), call("activo", True)],
        )

    def test_user_cannot_read_another_branch(self):
        response = self.client.get(
            "/api/sucursal/colaboradores/8",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_branch_preferences_default_to_enabled_and_hide_email_addresses(self):
        self.query.execute.side_effect = [
            SimpleNamespace(data=[
                {
                    "id_colaborador": 42,
                    "nombre": "Ana",
                    "apellido": "Prueba",
                    "correo": "ana@example.invalid",
                },
            ]),
            SimpleNamespace(data=[
                {
                    "destinatario_tipo": "colaborador",
                    "id_colaborador": 42,
                    "tipo_notificacion": "salida",
                    "habilitada": False,
                },
            ]),
        ]

        response = self.client.get(
            "/api/sucursal/preferencias-correo/7",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {
            "sucursal": {"entrega": True, "salida": True},
            "colaboradores": [{
                "id_colaborador": 42,
                "nombre": "Ana Prueba",
                "entrega": True,
                "salida": False,
            }],
        })
        self.assertNotIn("correo", response.text)

    def test_user_cannot_read_another_branch_preferences(self):
        response = self.client.get(
            "/api/sucursal/preferencias-correo/8",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_user_updates_branch_email_preferences(self):
        response = self.client.put(
            "/api/sucursal/preferencias-correo/7",
            headers=self.authorize_as(branch_id=7),
            json={"entregas": False, "salidas": True},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"status": "success"})
        app_module.db.client.rpc.assert_called_once_with(
            "actualizar_preferencias_correo",
            {
                "p_id_sucursal": 7,
                "p_id_colaborador": None,
                "p_entregas": False,
                "p_salidas": True,
                "p_id_usuario": "test-user-id",
            },
        )

    def test_user_updates_own_colleague_preferences(self):
        response = self.client.put(
            "/api/sucursal/preferencias-correo/7/colaboradores/42",
            headers=self.authorize_as(branch_id=7),
            json={"entregas": True, "salidas": False},
        )

        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with(
            "actualizar_preferencias_correo",
            {
                "p_id_sucursal": 7,
                "p_id_colaborador": 42,
                "p_entregas": True,
                "p_salidas": False,
                "p_id_usuario": "test-user-id",
            },
        )

    def test_user_cannot_update_another_branch_preferences(self):
        response = self.client.put(
            "/api/sucursal/preferencias-correo/8",
            headers=self.authorize_as(branch_id=7),
            json={"entregas": False, "salidas": False},
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_initial_count_is_disabled_by_default(self):
        with patch.dict(os.environ, {"SGI_CONTEOS_INICIALES_ENABLED": "false"}):
            response = self.client.post(
                "/api/sucursal/7/conteos-iniciales",
                headers=self.authorize_as(branch_id=7),
                json={"id_producto": 5, "talla": "M"},
            )
        self.assertEqual(response.status_code, 503)
        app_module.db.client.rpc.assert_not_called()

    @patch.dict(os.environ, {"SGI_CONTEOS_INICIALES_ENABLED": "true"})
    def test_initial_count_start_restricts_branch_and_calls_rpc(self):
        headers = self.authorize_as(branch_id=7)
        response = self.client.post(
            "/api/sucursal/8/conteos-iniciales",
            headers=headers,
            json={"id_producto": 5, "talla": "M"},
        )
        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

        response = self.client.post(
            "/api/sucursal/7/conteos-iniciales",
            headers=headers,
            json={"id_producto": 5, "talla": " M "},
        )
        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("iniciar_conteo_inicial", {
            "p_clave": self.idempotency_key, "p_sucursal": 7, "p_producto": 5,
            "p_talla": "M", "p_usuario": "test-user-id",
        })

    @patch.dict(os.environ, {"SGI_CONTEOS_INICIALES_ENABLED": "true"})
    def test_initial_count_submit_requires_own_branch_and_passes_counts(self):
        self.query.execute.return_value = SimpleNamespace(data=[{"id": 42}])
        response = self.client.post(
            "/api/sucursal/7/conteos-iniciales/42/enviar",
            headers=self.authorize_as(branch_id=7),
            json={"stock": 9, "dotacion": [{"id_colaborador": 3, "cantidad": 2}]},
        )
        self.assertEqual(response.status_code, 200)
        self.assertIn(call("id_sucursal", 7), self.query.eq.call_args_list)
        app_module.db.client.rpc.assert_called_once_with("enviar_conteo_inicial", {
            "p_clave": self.idempotency_key, "p_id": 42, "p_usuario": "test-user-id",
            "p_stock": 9, "p_dotacion": [{"id_colaborador": 3, "cantidad": 2}],
        })

        app_module.db.client.rpc.reset_mock()
        self.query.execute.return_value = SimpleNamespace(data=[])
        response = self.client.post(
            "/api/sucursal/7/conteos-iniciales/43/enviar",
            headers=self.authorize_as(branch_id=7),
            json={"stock": 9, "dotacion": []},
        )
        self.assertEqual(response.status_code, 404)
        app_module.db.client.rpc.assert_not_called()

    @patch.dict(os.environ, {"SGI_CONTEOS_INICIALES_ENABLED": "true"})
    def test_initial_count_approval_requires_admin(self):
        response = self.client.post(
            "/api/superadmin/conteos-iniciales/42/resolver",
            headers=self.authorize_as(branch_id=7),
            json={"estado": "APROBADO"},
        )
        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

        response = self.client.post(
            "/api/superadmin/conteos-iniciales/42/resolver",
            headers=self.authorize_as(role="admin"),
            json={"estado": "APROBADO", "observacion": "  revisado  "},
        )
        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("resolver_conteo_inicial", {
            "p_clave": self.idempotency_key, "p_id": 42, "p_usuario": "test-user-id",
            "p_estado": "APROBADO", "p_observacion": "revisado",
        })

    def test_user_updates_low_stock_threshold_for_own_branch_item(self):
        updated = {"id_stock": 31, "id_sucursal": 7, "umbral_stock_bajo": 5}
        self.query.update.return_value = self.query
        self.query.select.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[updated])

        response = self.client.put(
            "/api/sucursal/inventario/7/31/umbral-alerta",
            headers=self.authorize_as(branch_id=7),
            json={"umbral_stock_bajo": 5},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), updated)
        app_module.db.client.table.assert_called_once_with("inventario_stock")
        self.query.update.assert_called_once_with({"umbral_stock_bajo": 5})
        self.assertEqual(
            self.query.eq.call_args_list,
            [call("id_stock", 31), call("id_sucursal", 7)],
        )

    def test_user_cannot_update_threshold_for_another_branch(self):
        response = self.client.put(
            "/api/sucursal/inventario/8/31/umbral-alerta",
            headers=self.authorize_as(branch_id=7),
            json={"umbral_stock_bajo": 5},
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_admin_can_update_threshold_in_any_branch(self):
        updated = {"id_stock": 31, "id_sucursal": 8, "umbral_stock_bajo": 0}
        self.query.update.return_value = self.query
        self.query.select.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[updated])

        response = self.client.put(
            "/api/superadmin/inventario/8/31/umbral-alerta",
            headers=self.authorize_as(role="admin"),
            json={"umbral_stock_bajo": 0},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), updated)
        self.query.update.assert_called_once_with({"umbral_stock_bajo": 0})

    def test_threshold_update_returns_not_found_for_missing_inventory_row(self):
        self.query.update.return_value = self.query
        self.query.select.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[])

        response = self.client.put(
            "/api/sucursal/inventario/7/999/umbral-alerta",
            headers=self.authorize_as(branch_id=7),
            json={"umbral_stock_bajo": 5},
        )

        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.json()["detail"], "Registro de inventario no encontrado.")

    def test_low_stock_threshold_rejects_negative_values(self):
        response = self.client.put(
            "/api/sucursal/inventario/7/31/umbral-alerta",
            headers=self.authorize_as(branch_id=7),
            json={"umbral_stock_bajo": -1},
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.table.assert_not_called()

    def test_employee_unlink_uses_atomic_rpc_and_authenticated_user(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 7, "activo": True}]
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42?accion_dotacion=merma",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["status"], "success")
        self.assert_idempotent_call(
            "desvinculacion",
            {
                "p_id_colaborador": 42,
                "p_id_usuario": "test-user-id",
                "p_accion_dotacion": "merma",
            },
        )
        self.query.delete.assert_not_called()

    def test_employee_unlink_returns_dotation_warning_from_atomic_rpc(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 7, "activo": True}]
        )
        self.rpc.execute.return_value = SimpleNamespace(
            data={"status": "warning", "message": "El colaborador tiene dotación activa."}
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["status"], "warning")
        self.assertEqual(
            response.json()["message"],
            "El colaborador tiene dotación activa.",
        )
        self.assert_idempotent_call(
            "desvinculacion",
            {
                "p_id_colaborador": 42,
                "p_id_usuario": "test-user-id",
                "p_accion_dotacion": None,
            },
        )

    def test_employee_unlink_passes_stock_recovery_choice_to_atomic_rpc(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 7, "activo": True}]
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42?accion_dotacion=stock",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["status"], "success")
        self.assert_idempotent_call(
            "desvinculacion",
            {
                "p_id_colaborador": 42,
                "p_id_usuario": "test-user-id",
                "p_accion_dotacion": "stock",
            },
        )

    def test_employee_unlink_rejects_another_branch_before_rpc(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 8, "activo": True}]
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42?accion_dotacion=stock",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_employee_unlink_returns_controlled_error_from_atomic_rpc(self):
        from postgrest.exceptions import APIError

        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 7, "activo": True}]
        )
        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "Hay registros de stock duplicados."}
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42?accion_dotacion=stock",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 400)
        self.assertEqual(response.json()["detail"], "Hay registros de stock duplicados.")
        self.query.delete.assert_not_called()

    def test_employee_unlink_hides_inactive_employee(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_sucursal": 7, "activo": False}]
        )

        response = self.client.delete(
            "/api/sucursal/colaboradores/42",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 404)
        app_module.db.client.rpc.assert_not_called()

    def test_regular_user_cannot_open_superadmin_api(self):
        response = self.client.get(
            "/api/superadmin/sucursales",
            headers=self.authorize_as(role="usuario"),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_admin_can_open_superadmin_api(self):
        response = self.client.get(
            "/api/superadmin/sucursales",
            headers=self.authorize_as(role="admin"),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), [])
        app_module.db.client.table.assert_called_once_with("sucursal_usuaria")

    def test_financial_summary_is_admin_only(self):
        response = self.client.get(
            "/api/superadmin/resumen-stock-facturas",
            headers=self.authorize_as(role="usuario"),
        )
        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_financial_summary_reads_all_pages_and_excludes_cancelled_invoices(self):
        sucursal = {"nombre_suc": "Sede"}
        stock = [
            {"id_stock": 1, "id_sucursal": 7, "id_producto": 4, "talla": "M",
             "cantidad_disponible": 2, "sucursal_usuaria": sucursal,
             "producto_catalogo": {"precio_unitario": "1200.5"}},
            {"id_stock": 2, "id_sucursal": 7, "id_producto": 5, "talla": "L",
             "cantidad_disponible": 1, "sucursal_usuaria": sucursal,
             "producto_catalogo": {"precio_unitario": 100}},
        ]
        facturas = [
            {"id_factura": 1, "id_sucursal": 7, "sucursal_usuaria": sucursal, "total_impreso": 4000},
            {"id_factura": 2, "id_sucursal": 7, "sucursal_usuaria": sucursal, "total_impreso": 3000},
            {"id_factura": 3, "id_sucursal": 7, "sucursal_usuaria": sucursal},
        ]
        tablas = {}
        for nombre, paginas in {
            "inventario_stock": [[stock[0]], [stock[1]], []],
            "factura_ingreso": [facturas, []],
            "anulacion_factura_solicitud": [[{"id_solicitud": 1, "id_factura": 2}], []],
        }.items():
            consulta = Mock()
            for metodo in ("select", "eq", "gt", "order", "limit"):
                getattr(consulta, metodo).return_value = consulta
            consulta.execute.side_effect = [SimpleNamespace(data=pagina) for pagina in paginas]
            tablas[nombre] = consulta
        app_module.db.client.table.side_effect = lambda nombre: tablas[nombre]
        self.addCleanup(lambda: setattr(app_module.db.client.table, "side_effect", None))

        response = self.client.get(
            "/api/superadmin/resumen-stock-facturas",
            headers=self.authorize_as(role="admin"),
        )
        self.assertEqual(response.status_code, 200)
        total = response.json()["totales"]
        self.assertEqual(total["valor_stock"], "2501.0")
        self.assertEqual(total["monto_facturas"], "4000")
        self.assertEqual(total["facturas_sin_monto"], 1)
        self.assertEqual(total["facturas_anuladas"], 1)
        self.assertEqual(tablas["inventario_stock"].gt.call_count, 2)

    def test_regular_user_cannot_read_invoice_audit(self):
        response = self.client.get(
            "/api/superadmin/facturas/18/auditoria",
            headers=self.authorize_as(role="usuario"),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_admin_can_read_invoice_audit(self):
        event = {"id_auditoria": 3, "id_factura": 18, "accion": "FACTURA_CREADA"}
        self.query.order.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[event])

        response = self.client.get(
            "/api/superadmin/facturas/18/auditoria",
            headers=self.authorize_as(role="admin"),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), [event])
        app_module.db.client.table.assert_called_once_with("auditoria_factura")
        self.query.eq.assert_called_once_with("id_factura", 18)

    def test_invoice_cancellation_request_uses_authenticated_actor(self):
        self.rpc.execute.return_value = SimpleNamespace(
            data={"status": "success", "id_solicitud": 41}
        )

        response = self.client.post(
            "/api/sucursal/solicitar-anulacion",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_factura": 18,
                "motivo": "Error de digitación",
                "id_sucursal": 99,
                "id_usuario_solicita": "untrusted-client-user-id",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["id_solicitud"], 41)
        self.assert_idempotent_call(
            "solicitud_anulacion",
            {
                "p_id_factura": 18,
                "p_id_usuario_solicita": "test-user-id",
                "p_motivo": "Error de digitación",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_invoice_cancellation_request_returns_conflict_error(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "Esta factura ya tiene una solicitud pendiente."}
        )

        response = self.client.post(
            "/api/sucursal/solicitar-anulacion",
            headers=self.authorize_as(branch_id=7),
            json={"id_factura": 18, "motivo": "Duplicada"},
        )

        self.assertEqual(response.status_code, 409)
        self.assertEqual(response.json()["detail"], "Esta factura ya tiene una solicitud pendiente.")

    def test_invoice_cancellation_resolution_uses_authenticated_admin(self):
        self.rpc.execute.return_value = SimpleNamespace(
            data={"status": "success", "warnings": ["Stock insuficiente."]}
        )

        response = self.client.put(
            "/api/superadmin/anulaciones-solicitudes/41/resolver",
            headers=self.authorize_as(role="admin"),
            json={
                "estado": "APROBADA",
                "observacion_resolucion": "Error confirmado",
                "id_usuario_resuelve": "untrusted-client-user-id",
                "tipo_solicitud": "FACTURA",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["warnings"], ["Stock insuficiente."])
        self.assert_idempotent_call(
            "resolver_anulacion",
            {
                "p_id_solicitud": 41,
                "p_estado": "APROBADA",
                "p_observacion_resolucion": "Error confirmado",
                "p_id_usuario_resuelve": "test-user-id",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_regular_user_cannot_resolve_invoice_cancellation(self):
        response = self.client.put(
            "/api/superadmin/anulaciones-solicitudes/41/resolver",
            headers=self.authorize_as(role="usuario"),
            json={"estado": "RECHAZADA", "observacion_resolucion": ""},
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()
        app_module.db.client.table.assert_not_called()

    def test_regular_user_cannot_manage_product_catalog(self):
        response = self.client.post(
            "/api/superadmin/productos-catalogo",
            headers=self.authorize_as(role="usuario"),
            json={
                "nombre_item": "Polera",
                "categoria": "Uniforme",
                "tipo_prenda": "Superior",
                "talla": "M",
                "precio_unitario": 1000,
            },
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_catalog_selector_returns_only_active_products(self):
        self.query.order.return_value = self.query
        product = {"id_producto": 12, "nombre_item": "Polera", "activo": True}
        self.query.execute.return_value = SimpleNamespace(data=[product])

        response = self.client.get(
            "/api/sucursal/productos-catalogo",
            headers=self.authorize_as(),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), [product])
        self.query.eq.assert_called_once_with("activo", True)

    def test_admin_catalog_list_includes_active_and_inactive_products(self):
        self.query.order.return_value = self.query
        products = [
            {"id_producto": 12, "nombre_item": "Polera", "activo": True},
            {"id_producto": 13, "nombre_item": "Pantalón", "activo": False},
        ]
        self.query.execute.return_value = SimpleNamespace(data=products)

        response = self.client.get(
            "/api/superadmin/productos-catalogo",
            headers=self.authorize_as(role="admin"),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), products)
        self.query.eq.assert_not_called()

    def test_admin_creates_product_catalog_entry(self):
        self.query.insert.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_producto": 12, "nombre_item": "Polera"}]
        )

        response = self.client.post(
            "/api/superadmin/productos-catalogo",
            headers=self.authorize_as(role="admin"),
            json={
                "nombre_item": "  Polera  ",
                "categoria": " Uniforme ",
                "tipo_prenda": "Superior",
                "talla": " M ",
                "precio_unitario": 1000,
                "tiene_variacion_genero": False,
            },
        )

        self.assertEqual(response.status_code, 201)
        self.assertEqual(response.json()["id_producto"], 12)
        self.query.insert.assert_called_once_with(
            {
                "nombre_item": "Polera",
                "categoria": "Uniforme",
                "tipo_prenda": "Superior",
                "talla": "M",
                "precio_unitario": 1000.0,
                "tiene_variacion_genero": False,
            }
        )

    def test_admin_updates_product_through_atomic_rpc(self):
        updated = {"id_producto": 12, "nombre_item": "Polera nueva"}
        self.rpc.execute.return_value = SimpleNamespace(data=updated)

        response = self.client.put(
            "/api/superadmin/productos-catalogo/12",
            headers=self.authorize_as(role="admin"),
            json={
                "nombre_item": "Polera nueva",
                "categoria": "Uniforme",
                "tipo_prenda": "Superior",
                "talla": "M",
                "precio_unitario": 1200,
                "tiene_variacion_genero": True,
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), updated)
        app_module.db.client.rpc.assert_called_once_with(
            "actualizar_producto_catalogo_atomico",
            {
                "p_id_producto": 12,
                "p_nombre_item": "Polera nueva",
                "p_categoria": "Uniforme",
                "p_tipo_prenda": "Superior",
                "p_talla": "M",
                "p_precio_unitario": 1200.0,
                "p_tiene_variacion_genero": True,
                "p_id_usuario": "test-user-id",
            },
        )

    def test_catalog_update_reports_used_product_conflict(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "El producto ya tiene historial."}
        )

        response = self.client.put(
            "/api/superadmin/productos-catalogo/12",
            headers=self.authorize_as(role="admin"),
            json={
                "nombre_item": "Polera nueva",
                "categoria": "Uniforme",
                "tipo_prenda": "Superior",
                "talla": "M",
                "precio_unitario": 1200,
            },
        )

        self.assertEqual(response.status_code, 409)
        self.assertEqual(response.json()["detail"], "El producto ya tiene historial.")

    def test_catalog_update_reports_missing_product(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0002", "message": "Producto no encontrado."}
        )

        response = self.client.put(
            "/api/superadmin/productos-catalogo/999",
            headers=self.authorize_as(role="admin"),
            json={
                "nombre_item": "Polera",
                "categoria": "Uniforme",
                "tipo_prenda": "Superior",
                "talla": "M",
                "precio_unitario": 1200,
            },
        )

        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.json()["detail"], "Producto no encontrado.")

    def test_admin_changes_catalog_product_status(self):
        updated = {"id_producto": 12, "activo": False}
        self.query.update.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[updated])

        response = self.client.patch(
            "/api/superadmin/productos-catalogo/12/estado",
            headers=self.authorize_as(role="admin"),
            json={"activo": False},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), updated)
        self.query.update.assert_called_once_with({"activo": False})

    def test_login_rejects_invalid_credentials(self):
        app_module.db.login_user.return_value = None

        response = self.client.post(
            "/api/login",
            json={"email": "demo@example.invalid", "password": "wrong-password"},
        )

        self.assertEqual(response.status_code, 401)

    def test_login_returns_profile_and_tokens(self):
        app_module.db.login_user.return_value = SimpleNamespace(
            user=SimpleNamespace(id="test-user-id"),
            session=SimpleNamespace(
                access_token="test-access-token",
                refresh_token="test-refresh-token",
            ),
        )
        self.query.execute.return_value = SimpleNamespace(
            data=[
                {
                    "id_suc": 7,
                    "id_usuario": "test-user-id",
                    "nombre_suc": "Sucursal demo",
                    "rol": "admin",
                    "estado": True,
                }
            ]
        )

        response = self.client.post(
            "/api/login",
            json={"email": "demo@example.invalid", "password": "test-password"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["rol"], "admin")
        self.assertEqual(response.json()["id_suc"], 7)
        self.assertEqual(response.json()["access_token"], "test-access-token")
        self.assertEqual(response.json()["refresh_token"], "test-refresh-token")

    def test_login_rejects_auth_user_without_branch_profile(self):
        app_module.db.login_user.return_value = SimpleNamespace(
            user=SimpleNamespace(id="unlinked-user-id"),
            session=SimpleNamespace(
                access_token="test-access-token",
                refresh_token="test-refresh-token",
            ),
        )

        response = self.client.post(
            "/api/login",
            json={"email": "demo@example.invalid", "password": "test-password"},
        )

        self.assertEqual(response.status_code, 403)
        self.assertIn("sucursal o rol", response.json()["detail"])

    def test_delivery_is_sent_as_one_rpc_with_authenticated_user(self):
        response = self.client.post(
            "/api/sucursal/entregas-masivas",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_colaborador": 42,
                "id_sucursal": 7,
                "id_usuario_actual": "untrusted-client-user-id",
                "items": [
                    {
                        "id_producto": 5,
                        "talla": "M",
                        "cantidad": 2,
                        "nombre_prenda": "Polera",
                    }
                ],
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["status"], "success")
        self.assert_idempotent_call(
            "entrega",
            {
                "p_id_colaborador": 42,
                "p_items": [{"id_producto": 5, "talla": "M", "cantidad": 2}],
                "p_id_usuario_despacha": "test-user-id",
                "p_id_sucursal": 7,
                "p_motivo": None,
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_delivery_passes_trimmed_optional_reason_to_traceable_rpc(self):
        response = self.client.post(
            "/api/sucursal/entregas-masivas",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_colaborador": 42,
                "id_sucursal": 7,
                "motivo": "  Reposición por desgaste  ",
                "items": [{"id_producto": 5, "talla": "M", "cantidad": 1}],
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "entrega",
            {
                "p_id_colaborador": 42,
                "p_items": [{"id_producto": 5, "talla": "M", "cantidad": 1}],
                "p_id_usuario_despacha": "test-user-id",
                "p_id_sucursal": 7,
                "p_motivo": "Reposición por desgaste",
            },
        )

    def test_delivery_returns_controlled_stock_error_from_rpc(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "Stock insuficiente para producto ID 5 talla M."}
        )

        response = self.client.post(
            "/api/sucursal/entregas-masivas",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_colaborador": 42,
                "id_sucursal": 7,
                "items": [{"id_producto": 5, "talla": "M", "cantidad": 2}],
            },
        )

        self.assertEqual(response.status_code, 400)
        self.assertEqual(
            response.json()["detail"],
            "Stock insuficiente para producto ID 5 talla M.",
        )

    def test_delivery_validates_nonempty_items_before_calling_rpc(self):
        response = self.client.post(
            "/api/sucursal/entregas-masivas",
            headers=self.authorize_as(branch_id=7),
            json={"id_colaborador": 42, "id_sucursal": 7, "items": []},
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_delivery_cannot_target_another_branch(self):
        response = self.client.post(
            "/api/sucursal/entregas-masivas",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_colaborador": 42,
                "id_sucursal": 8,
                "items": [{"id_producto": 5, "talla": "M", "cantidad": 2}],
            },
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_invoice_is_sent_as_one_rpc_with_authenticated_user(self):
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=self.authorize_as(role="admin", branch_id=7),
            json={
                "correlativo_factura": 20261114,
                "rut_proveedor": "TEST-123",
                "nombre_proveedor": "Proveedor ficticio",
                "id_sucursal": 7,
                "id_usuario_registra": "untrusted-client-user-id",
                "items": [
                    {"id_producto": 5, "talla": "M", "cantidad": 4},
                    {"id_producto": 5, "talla": "M", "cantidad": 2},
                ],
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "factura",
            {
                "p_correlativo_factura": 20261114,
                "p_rut_proveedor": "TEST-123",
                "p_nombre_proveedor": "Proveedor ficticio",
                "p_id_sucursal": 7,
                "p_id_usuario_registra": "test-user-id",
                "p_items": [
                    {"id_producto": 5, "talla": "M", "cantidad": 4},
                    {"id_producto": 5, "talla": "M", "cantidad": 2},
                ],
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_complete_invoice_upload_and_transaction_include_document_and_prices(self):
        headers = self.authorize_as(role="admin")
        reserva = Mock()
        reserva.execute.return_value = SimpleNamespace(data={"status": "success", "estado": "RESERVADO"})
        registro = Mock()
        registro.execute.return_value = SimpleNamespace(data={"status": "success", "id_factura": 44})
        app_module.db.client.rpc.side_effect = lambda name, params: reserva if name == "reservar_comprobante_factura" else registro
        bucket = Mock()
        app_module.db.client.storage.from_.return_value = bucket
        body = {
            "correlativo_factura": 12, "rut_proveedor": "12.345.678-5",
            "nombre_proveedor": "Proveedor ficticio", "id_sucursal": 7,
            "fecha_emision": "2026-01-01", "total_impreso": 5000,
            "items": [{"id_producto": 5, "talla": "M", "cantidad": 2, "precio_unitario": 2000}],
            "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode(),
        }
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "true"}):
            response = self.client.post("/api/sucursal/facturas-completas", headers=headers, json=body)
        self.assertEqual(response.status_code, 200)
        calls = app_module.db.client.rpc.call_args_list
        self.assertEqual([entry.args[0] for entry in calls], [
            "reservar_comprobante_factura", "registrar_factura_completa_idempotente"
        ])
        self.assertEqual(calls[1].args[1]["p_datos"]["rut_proveedor"], "12345678-5")
        self.assertEqual(calls[1].args[1]["p_datos"]["total_impreso"], 5000)
        self.assertEqual(calls[1].args[1]["p_datos"]["items"][0]["precio_unitario"], 2000)
        self.assertEqual(bucket.upload.call_args.args[1], b"%PDF-1.7\n")

    def test_complete_invoice_rejects_bad_rut_and_failed_upload_without_registration(self):
        headers = self.authorize_as(role="admin")
        body = {
            "correlativo_factura": 12, "rut_proveedor": "12.345.678-9",
            "nombre_proveedor": "Proveedor ficticio", "id_sucursal": 7,
            "fecha_emision": "2026-01-01", "total_impreso": 5000,
            "items": [{"id_producto": 5, "talla": "M", "cantidad": 2, "precio_unitario": 2000}],
            "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode(),
        }
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "true"}):
            response = self.client.post("/api/sucursal/facturas-completas", headers=headers, json=body)
            self.assertEqual(response.status_code, 422)
            app_module.db.client.rpc.assert_not_called()
            body["rut_proveedor"] = "12.345.678-5"
            self.rpc.execute.return_value = SimpleNamespace(data={"status": "success"})
            bucket = Mock()
            bucket.upload.side_effect = RuntimeError("unavailable")
            app_module.db.client.storage.from_.return_value = bucket
            with self.assertLogs("main", level="ERROR"):
                response = self.client.post("/api/sucursal/facturas-completas", headers=headers, json=body)
            self.assertEqual(response.status_code, 503)
            self.assertEqual(app_module.db.client.rpc.call_args.args[0], "reservar_comprobante_factura")
            self.assertEqual(app_module.db.client.rpc.call_count, 1)

    def test_complete_invoice_rejects_cross_branch_and_legacy_path_when_enabled(self):
        headers = self.authorize_as()
        body = {
            "correlativo_factura": 12, "rut_proveedor": "12.345.678-5",
            "nombre_proveedor": "Proveedor ficticio", "id_sucursal": 8,
            "fecha_emision": "2026-01-01", "total_impreso": 0,
            "items": [{"id_producto": 5, "talla": "M", "cantidad": 1, "precio_unitario": 0}],
            "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode(),
        }
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "true"}):
            response = self.client.post("/api/sucursal/facturas-completas", headers=headers, json=body)
            self.assertEqual(response.status_code, 403)
            legacy = self.client.post("/api/sucursal/facturas", headers=headers, json=body)
            self.assertEqual(legacy.status_code, 410)
        app_module.db.client.rpc.assert_not_called()

    def test_complete_invoice_reservation_conflict_does_not_upload(self):
        body = {
            "correlativo_factura": 12, "rut_proveedor": "12.345.678-5",
            "nombre_proveedor": "Proveedor ficticio", "id_sucursal": 7,
            "fecha_emision": "2026-01-01", "total_impreso": 0,
            "items": [{"id_producto": 5, "talla": "M", "cantidad": 1, "precio_unitario": 0}],
            "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode(),
        }
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "conflict"})
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "true"}):
            with patch.object(app_module.db.client.storage, "from_") as bucket:
                response = self.client.post("/api/sucursal/facturas-completas", headers=self.authorize_as(), json=body)
        self.assertEqual(response.status_code, 409)
        bucket.assert_not_called()
        self.assertEqual(app_module.db.client.rpc.call_count, 1)

    def test_pending_receipts_are_admin_only_and_paginated(self):
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "false"}):
            response = self.client.get("/api/superadmin/comprobantes-pendientes", headers=self.authorize_as(role="admin"))
            self.assertEqual(response.json(), {"disponible": False})
            app_module.db.client.table.assert_not_called()
        with patch.dict(os.environ, {"SGI_FACTURAS_COMPLETAS_ENABLED": "true"}):
            response = self.client.get("/api/superadmin/comprobantes-pendientes", headers=self.authorize_as())
            self.assertEqual(response.status_code, 403)
            app_module.db.client.table.assert_not_called()
            self.query.execute.return_value = SimpleNamespace(data=[
                {"clave": str(i), "id_sucursal": 7, "fecha_creacion": "2026-01-01"}
                for i in range(3)
            ])
            response = self.client.get("/api/superadmin/comprobantes-pendientes?offset=2&limit=2",
                                       headers=self.authorize_as(role="admin"))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(len(response.json()["items"]), 2)
        self.assertTrue(response.json()["has_more"])
        self.query.range.assert_called_once_with(2, 4)

    def test_invoice_attachment_requires_branch_and_matching_digest(self):
        content = b"%PDF-1.7\n"
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id_sucursal": 7, "comprobante_path": "private/file.pdf",
            "comprobante_tipo": "application/pdf", "comprobante_sha256": hashlib.sha256(content).hexdigest(),
        }])
        bucket = Mock()
        bucket.download.return_value = content
        with patch.object(app_module.db.client.storage, "from_", return_value=bucket):
            response = self.client.get("/api/sucursal/facturas/44/comprobante", headers=self.authorize_as(branch_id=8))
            self.assertEqual(response.status_code, 403)
            bucket.download.assert_not_called()
            response = self.client.get("/api/sucursal/facturas/44/comprobante", headers=self.authorize_as())
            self.assertEqual(response.status_code, 200)
            self.assertEqual(response.content, content)
            self.assertEqual(response.headers["cache-control"], "no-store")
            bucket.download.return_value = b"altered"
            with self.assertLogs("main", level="ERROR"):
                response = self.client.get("/api/sucursal/facturas/44/comprobante", headers=self.authorize_as())
            self.assertEqual(response.status_code, 503)

    def test_notifications_disabled_without_accessing_the_schema(self):
        self.assertEqual(self.client.get("/api/notificaciones").status_code, 401)
        self.assertEqual(self.client.put("/api/notificaciones/1/leida").status_code, 401)
        with patch.dict(os.environ, {"SGI_NOTIFICACIONES_ENABLED": "false"}):
            response = self.client.get("/api/notificaciones/configuracion", headers=self.authorize_as())
            self.assertEqual(response.json(), {"habilitado": False, "captura": False})
            self.assertEqual(response.headers["cache-control"], "no-store")
            response = self.client.get("/api/notificaciones", headers=self.authorize_as())
            self.assertEqual(response.status_code, 503)
        app_module.db.client.table.assert_not_called()
        app_module.db.client.rpc.assert_not_called()

    def test_notifications_use_authenticated_account_for_list_and_read(self):
        self.query.execute.return_value = SimpleNamespace(data=[{"capturar": True}])
        self.rpc.execute.return_value = SimpleNamespace(data={"items": [], "has_more": False})
        with patch.dict(os.environ, {"SGI_NOTIFICACIONES_ENABLED": "true"}):
            response = self.client.get("/api/notificaciones?offset=20&limit=10", headers=self.authorize_as())
            self.assertEqual(response.json(), {"items": [], "has_more": False})
            self.assertEqual(response.headers["cache-control"], "no-store")
            app_module.db.client.rpc.assert_called_with("listar_notificaciones_internas", {
                "p_usuario": "test-user-id", "p_offset": 20, "p_limit": 10,
            })
            self.rpc.execute.return_value = SimpleNamespace(data={"status": "success"})
            response = self.client.put("/api/notificaciones/9/leida", headers=self.authorize_as())
            self.assertEqual(response.status_code, 200)
            app_module.db.client.rpc.assert_called_with("marcar_notificacion_interna_leida", {
                "p_usuario": "test-user-id", "p_notificacion": 9,
            })

    def test_notifications_report_denied_access_and_invalid_results(self):
        from postgrest.exceptions import APIError

        self.query.execute.return_value = SimpleNamespace(data=[{"capturar": False}])
        with patch.dict(os.environ, {"SGI_NOTIFICACIONES_ENABLED": "true"}):
            self.rpc.execute.side_effect = APIError({"code": "P0002", "message": "Notificación no encontrada."})
            response = self.client.put("/api/notificaciones/2/leida", headers=self.authorize_as())
            self.assertEqual(response.status_code, 404)
            self.rpc.execute.side_effect = None
            self.rpc.execute.return_value = SimpleNamespace(data=None)
            response = self.client.get("/api/notificaciones", headers=self.authorize_as())
            self.assertEqual(response.status_code, 503)
            self.query.execute.return_value = SimpleNamespace(data=[])
            response = self.client.get("/api/notificaciones/configuracion", headers=self.authorize_as())
            self.assertEqual(response.status_code, 503)

    def test_invoice_corrections_require_configured_schema_and_roles(self):
        body = {"id_factura": 44, "version_correccion": 0, "motivo": "Error", "correlativo_factura": 20}
        env = {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "false", "SGI_CORRECCIONES_FACTURAS_ENABLED": "true"}
        with patch.dict(os.environ, env):
            response = self.client.post("/api/sucursal/correcciones-facturas", headers=self.authorize_as(), json=body)
            self.assertEqual(response.status_code, 503)
        env["SGI_CORRECCIONES_FACTURAS_SCHEMA_READY"] = "true"
        with patch.dict(os.environ, env):
            response = self.client.post("/api/superadmin/correcciones-facturas/1/resolver",
                                        headers=self.authorize_as(), json={"estado": "APROBADA", "observacion": "Revisado"})
            self.assertEqual(response.status_code, 403)
            body["precio_unitario"] = 10
            response = self.client.post("/api/sucursal/correcciones-facturas", headers=self.authorize_as(), json=body)
            self.assertEqual(response.status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_invoice_correction_reserves_document_and_submits_with_version(self):
        body = {
            "id_factura": 44, "version_correccion": 9, "motivo": "Corregir folio",
            "correlativo_factura": 20, "rut_proveedor": "12.345.678-5",
            "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode(),
        }
        self.query.execute.return_value = SimpleNamespace(data=[{"id_sucursal": 7}])
        reserva = Mock()
        reserva.execute.return_value = SimpleNamespace(data={"status": "success"})
        solicitud = Mock()
        solicitud.execute.return_value = SimpleNamespace(data={"status": "success", "id_correccion": 12})
        app_module.db.client.rpc.side_effect = lambda name, params: reserva if name == "reservar_comprobante_factura" else solicitud
        bucket = Mock()
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "true"}):
            with patch.object(app_module.db.client.storage, "from_", return_value=bucket):
                response = self.client.post("/api/sucursal/correcciones-facturas", headers=self.authorize_as(), json=body)
        self.assertEqual(response.status_code, 200)
        calls = app_module.db.client.rpc.call_args_list
        self.assertEqual([entry.args[0] for entry in calls], ["reservar_comprobante_factura", "solicitar_correccion_factura"])
        self.assertEqual(calls[0].args[1]["p_hash"], calls[1].args[1]["p_hash"])
        self.assertEqual(calls[1].args[1]["p_version"], 9)
        self.assertEqual(calls[1].args[1]["p_cambios"]["rut_proveedor"], "12345678-5")
        self.assertEqual(bucket.upload.call_args.args[1], b"%PDF-1.7\n")

    def test_invoice_correction_never_uploads_for_another_branch(self):
        self.query.execute.return_value = SimpleNamespace(data=[{"id_sucursal": 8}])
        body = {"id_factura": 44, "version_correccion": 0, "motivo": "Error",
                "comprobante_base64": base64.b64encode(b"%PDF-1.7\n").decode()}
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "true"}):
            with patch.object(app_module.db.client.storage, "from_") as bucket:
                for role in ("usuario", "admin"):
                    response = self.client.post("/api/sucursal/correcciones-facturas",
                                                headers=self.authorize_as(role=role), json=body)
                    self.assertEqual(response.status_code, 403)
        bucket.assert_not_called()
        app_module.db.client.rpc.assert_not_called()

    def test_invoice_correction_list_hides_storage_paths_and_limits_branch(self):
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id": 2, "id_factura": 44, "id_sucursal": 7, "id_usuario": "actor", "fecha": "2026-01-01",
            "motivo": "Corrección", "anterior": {"correlativo_factura": 1, "rut_proveedor": "6-K",
            "nombre_proveedor": "Antes", "comprobante_path": "private/old"},
            "propuesto": {"correlativo_factura": 2, "rut_proveedor": "6-K", "nombre_proveedor": "Después",
                          "comprobante_path": "private/new", "comprobante_sha256": "secret-hash"},
            "correccion_factura_resolucion": None,
        }])
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "false"}):
            response = self.client.get("/api/sucursal/7/correcciones-facturas", headers=self.authorize_as())
        self.assertEqual(response.status_code, 200)
        self.query.eq.assert_called_with("id_sucursal", 7)
        item = response.json()["items"][0]
        self.assertTrue(item["comprobante_nuevo"])
        self.assertNotIn("comprobante_path", item["propuesto"])
        self.assertNotIn("comprobante_sha256", item["propuesto"])

    def test_invoice_correction_resolution_reuses_key_and_hash_on_retry(self):
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "success", "estado": "APROBADA"})
        body = {"estado": "APROBADA", "observacion": "Comprobante revisado"}
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "true"}):
            headers = self.authorize_as(role="admin")
            first = self.client.post("/api/superadmin/correcciones-facturas/2/resolver", headers=headers, json=body)
            second = self.client.post("/api/superadmin/correcciones-facturas/2/resolver", headers=headers, json=body)
        self.assertEqual((first.status_code, second.status_code), (200, 200))
        first_params = app_module.db.client.rpc.call_args_list[0].args[1]
        second_params = app_module.db.client.rpc.call_args_list[1].args[1]
        self.assertEqual(first_params, second_params)
        self.assertEqual(first_params["p_clave"], self.idempotency_key)

    def test_invoice_history_uses_current_correction_without_losing_original(self):
        factura = {"id_factura": 44, "correlativo_factura": 1, "rut_proveedor": "6-K",
                   "nombre_proveedor": "Anterior", "comprobante_path": None}
        vigente = {"id_factura": 44, "correlativo_factura": 2, "rut_proveedor": "6-K",
                   "nombre_proveedor": "Corregido", "comprobante_path": "private/file",
                   "comprobante_tipo": "application/pdf", "comprobante_sha256": "a" * 64,
                   "version_correccion": 9}
        tabla_factura, tabla_vigente = Mock(), Mock()
        tabla_factura.select.return_value.eq.return_value.order.return_value.execute.return_value = SimpleNamespace(data=[factura])
        tabla_vigente.select.return_value.in_.return_value.execute.return_value = SimpleNamespace(data=[vigente])
        app_module.db.client.table.side_effect = lambda name: tabla_factura if name == "factura_ingreso" else tabla_vigente
        try:
            with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "false"}):
                response = self.client.get("/api/sucursal/facturas-historial/7", headers=self.authorize_as())
        finally:
            app_module.db.client.table.side_effect = None
        self.assertEqual(response.status_code, 200)
        item = response.json()[0]
        self.assertEqual(item["correlativo_factura"], 2)
        self.assertEqual(item["datos_originales"]["correlativo_factura"], 1)
        self.assertEqual(item["comprobante_path"], "private/file")

    def test_proposed_attachment_is_private_to_branch_and_verified(self):
        content = b"%PDF-1.7\n"
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id_sucursal": 7, "anterior": {"comprobante_path": None},
            "propuesto": {"comprobante_path": "private/new", "comprobante_tipo": "application/pdf",
                          "comprobante_sha256": hashlib.sha256(content).hexdigest()},
        }])
        bucket = Mock()
        bucket.download.return_value = content
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true"}):
            with patch.object(app_module.db.client.storage, "from_", return_value=bucket):
                response = self.client.get("/api/sucursal/correcciones-facturas/2/comprobante", headers=self.authorize_as(branch_id=8))
                self.assertEqual(response.status_code, 403)
                bucket.download.assert_not_called()
                response = self.client.get("/api/sucursal/correcciones-facturas/2/comprobante", headers=self.authorize_as())
                self.assertEqual(response.status_code, 200)
                self.assertEqual(response.content, content)
                bucket.download.return_value = b"altered"
                with self.assertLogs("main", level="ERROR"):
                    response = self.client.get("/api/sucursal/correcciones-facturas/2/comprobante", headers=self.authorize_as())
                self.assertEqual(response.status_code, 503)

    def test_invoice_search_uses_corrected_data_when_schema_is_ready(self):
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id_factura": 44, "correlativo_factura": 20, "rut_proveedor": "6-K",
            "nombre_proveedor": "Proveedor corregido", "fecha_ingreso": "2026-01-01",
            "id_sucursal": 7, "nombre_suc": "Sucursal",
        }])
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "false"}):
            response = self.client.get("/api/busqueda-global?q=corregido&tipo=facturas", headers=self.authorize_as())
        self.assertEqual(response.status_code, 200)
        app_module.db.client.table.assert_called_with("factura_datos_vigentes")
        self.assertEqual(response.json()["items"][0]["titulo"], "Factura #20")
        self.assertIn("Proveedor corregido", response.json()["items"][0]["detalle"])

    def test_original_invoice_attachment_checks_branch_and_integrity(self):
        content = b"%PDF-1.7\n"
        self.query.execute.return_value = SimpleNamespace(data=[{
            "id_sucursal": 7, "comprobante_path": "private/original",
            "comprobante_tipo": "application/pdf", "comprobante_sha256": hashlib.sha256(content).hexdigest(),
        }])
        bucket = Mock()
        bucket.download.return_value = content
        with patch.dict(os.environ, {"SGI_CORRECCIONES_FACTURAS_SCHEMA_READY": "true", "SGI_CORRECCIONES_FACTURAS_ENABLED": "false"}):
            with patch.object(app_module.db.client.storage, "from_", return_value=bucket):
                response = self.client.get("/api/sucursal/facturas/44/comprobante-original", headers=self.authorize_as(branch_id=8))
                self.assertEqual(response.status_code, 403)
                bucket.download.assert_not_called()
                response = self.client.get("/api/sucursal/facturas/44/comprobante-original", headers=self.authorize_as())
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.content, content)

    def test_invoice_returns_duplicate_correlation_error_from_rpc(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "El correlativo de factura ya existe."}
        )

        response = self.client.post(
            "/api/sucursal/facturas",
            headers=self.authorize_as(role="admin", branch_id=7),
            json={
                "correlativo_factura": 20261114,
                "rut_proveedor": "TEST-123",
                "nombre_proveedor": "Proveedor ficticio",
                "id_sucursal": 7,
                "items": [{"id_producto": 5, "talla": "M", "cantidad": 4}],
            },
        )

        self.assertEqual(response.status_code, 400)
        self.assertEqual(response.json()["detail"], "El correlativo de factura ya existe.")

    def test_invoice_validates_nonempty_items_before_calling_rpc(self):
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=self.authorize_as(role="admin", branch_id=7),
            json={
                "correlativo_factura": 20261114,
                "rut_proveedor": "TEST-123",
                "nombre_proveedor": "Proveedor ficticio",
                "id_sucursal": 7,
                "items": [],
            },
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_invoice_cannot_target_another_branch_as_regular_user(self):
        response = self.client.post(
            "/api/sucursal/facturas",
            headers=self.authorize_as(role="usuario", branch_id=7),
            json={
                "correlativo_factura": 20261114,
                "rut_proveedor": "TEST-123",
                "nombre_proveedor": "Proveedor ficticio",
                "id_sucursal": 8,
                "items": [{"id_producto": 5, "talla": "M", "cantidad": 4}],
            },
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_inventory_stock_out_uses_atomic_rpc_and_authenticated_user(self):
        response = self.client.post(
            "/api/sucursal/stock-out/7",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "inventario",
                "tipo_salida": "Merma por desgaste",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 2,
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "salida",
            {
                "p_origen": "inventario",
                "p_id_colaborador": None,
                "p_id_usuario": "test-user-id",
                "p_id_producto": 5,
                "p_talla": "M",
                "p_cantidad": 2,
                "p_id_sucursal": 7,
                "p_tipo_salida": "Merma por desgaste",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_user_can_read_paginated_stock_out_history_for_own_branch(self):
        self.query.execute.return_value = SimpleNamespace(
            data=[{"id_salida": 2}, {"id_salida": 1}]
        )

        response = self.client.get(
            "/api/sucursal/salidas-historial/7?offset=50&limit=1",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(
            response.json(),
            {
                "items": [{"id_salida": 2}],
                "offset": 50,
                "limit": 1,
                "has_more": True,
            },
        )
        app_module.db.client.table.assert_called_once_with("salida_stock")
        self.query.eq.assert_called_once_with("id_sucursal_origen", 7)
        self.query.order.assert_called_once_with("fecha_salida", desc=True)
        self.query.range.assert_called_once_with(50, 51)

    def test_user_cannot_read_stock_out_history_for_another_branch(self):
        response = self.client.get(
            "/api/sucursal/salidas-historial/8",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

    def test_stock_out_history_rejects_invalid_pagination(self):
        response = self.client.get(
            "/api/sucursal/salidas-historial/7?offset=-1",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.table.assert_not_called()

    def test_employee_return_uses_atomic_rpc_with_employee_id(self):
        response = self.client.post(
            "/api/sucursal/stock-out/7",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "dotacion",
                "id_colaborador": 42,
                "tipo_salida": "Devolucion conforme a Stock",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 1,
            },
        )

        self.assertEqual(response.status_code, 200)
        parametros = app_module.db.client.rpc.call_args.args[1]["p_argumentos"]
        self.assertEqual(parametros["p_id_colaborador"], 42)
        self.assertEqual(parametros["p_tipo_salida"], "Devolucion conforme a Stock")

    def test_stock_out_rejects_nonpositive_quantity_before_calling_rpc(self):
        response = self.client.post(
            "/api/sucursal/stock-out/7",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "inventario",
                "tipo_salida": "Extravio",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 0,
            },
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_stock_out_rejects_unknown_origin_before_calling_rpc(self):
        response = self.client.post(
            "/api/sucursal/stock-out/7",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "otra",
                "tipo_salida": "Extravio",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 1,
            },
        )

        self.assertEqual(response.status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_stock_out_returns_controlled_error_from_rpc(self):
        from postgrest.exceptions import APIError

        self.rpc.execute.side_effect = APIError(
            {"code": "P0001", "message": "Stock insuficiente en inventario físico."}
        )

        response = self.client.post(
            "/api/sucursal/stock-out/7",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "inventario",
                "tipo_salida": "Extravio",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 3,
            },
        )

        self.assertEqual(response.status_code, 400)
        self.assertEqual(response.json()["detail"], "Stock insuficiente en inventario físico.")

    def test_stock_out_cannot_target_another_branch(self):
        response = self.client.post(
            "/api/sucursal/stock-out/8",
            headers=self.authorize_as(branch_id=7),
            json={
                "origen": "inventario",
                "tipo_salida": "Extravio",
                "id_producto": 5,
                "talla": "M",
                "cantidad": 1,
            },
        )

        self.assertEqual(response.status_code, 403)
        app_module.db.client.rpc.assert_not_called()

    def test_stock_transfer_request_uses_atomic_rpc_and_authenticated_user(self):
        response = self.client.post(
            "/api/sucursal/solicitar-transferencia-stock",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_sucursal_origen": 7,
                "id_sucursal_destino": 8,
                "id_producto": 5,
                "talla": "M",
                "cantidad": 2,
                "motivo": "Reposición",
                "id_usuario_solicita": "untrusted-client-user-id",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["status"], "success")
        self.assert_idempotent_call(
            "transferencia_stock",
            {
                "p_id_sucursal_origen": 7,
                "p_id_sucursal_destino": 8,
                "p_id_producto": 5,
                "p_talla": "M",
                "p_cantidad": 2,
                "p_motivo": "Reposición",
                "p_id_usuario": "test-user-id",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_employee_transfer_request_uses_atomic_rpc_and_authenticated_user(self):
        response = self.client.post(
            "/api/sucursal/solicitar-transferencia-colaborador",
            headers=self.authorize_as(branch_id=7),
            json={
                "id_colaborador": 42,
                "id_sucursal_origen": 7,
                "id_sucursal_destino": 8,
                "motivo": "Cambio de sede",
                "id_usuario_solicita": "untrusted-client-user-id",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "transferencia_colaborador",
            {
                "p_id_colaborador": 42,
                "p_id_sucursal_origen": 7,
                "p_id_sucursal_destino": 8,
                "p_motivo": "Cambio de sede",
                "p_id_usuario": "test-user-id",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_transfer_resolution_uses_atomic_rpc_and_authenticated_admin(self):
        response = self.client.put(
            "/api/superadmin/transferencia/stock/15/resolver",
            headers=self.authorize_as(role="admin"),
            json={
                "estado": "APROBADA",
                "observacion_resolucion": "",
                "id_usuario_resuelve": "untrusted-client-user-id",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "resolver_transferencia",
            {
                "p_tipo": "stock",
                "p_id_solicitud": 15,
                "p_estado": "APROBADA",
                "p_observacion_resolucion": "",
                "p_id_usuario": "test-user-id",
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_transfer_resolution_rejects_unknown_type_before_rpc(self):
        response = self.client.put(
            "/api/superadmin/transferencia/unknown/15/resolver",
            headers=self.authorize_as(role="admin"),
            json={"estado": "APROBADA", "observacion_resolucion": ""},
        )

        self.assertEqual(response.status_code, 400)
        app_module.db.client.rpc.assert_not_called()

    def test_transfer_batch_creation_uses_atomic_rpc_and_authenticated_admin(self):
        response = self.client.post(
            "/api/superadmin/lote-transferencia",
            headers=self.authorize_as(role="admin"),
            json={
                "id_sucursal_origen": 7,
                "ids_sucursales_destino": [8, 9],
                "id_usuario_envia": "untrusted-client-user-id",
                "motivo": "Distribución",
                "items": [
                    {"id_producto": 5, "talla": "M", "cantidad": 2},
                    {"id_producto": 6, "talla": "L", "cantidad": 1},
                ],
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "crear_lotes_transferencia",
            {
                "p_id_sucursal_origen": 7,
                "p_ids_sucursales_destino": [8, 9],
                "p_id_usuario_envia": "test-user-id",
                "p_motivo": "Distribución",
                "p_items": [
                    {"id_producto": 5, "talla": "M", "cantidad": 2},
                    {"id_producto": 6, "talla": "L", "cantidad": 1},
                ],
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_transfer_batch_resolution_uses_atomic_rpc_and_authenticated_user(self):
        response = self.client.put(
            "/api/sucursal/lote-transferencia/21/resolver",
            headers=self.authorize_as(branch_id=8),
            json={
                "estado": "RECIBIDO",
                "id_usuario_recibe": "untrusted-client-user-id",
            },
        )

        self.assertEqual(response.status_code, 200)
        self.assert_idempotent_call(
            "resolver_lote_transferencia",
            {
                "p_id_lote": 21,
                "p_estado": "RECIBIDO",
                "p_id_usuario": "test-user-id",
                "p_observacion_resolucion": None,
            },
        )
        app_module.db.client.table.assert_not_called()

    def test_transfer_batch_rejection_requires_observation_before_rpc(self):
        response = self.client.put(
            "/api/sucursal/lote-transferencia/21/resolver",
            headers=self.authorize_as(branch_id=8),
            json={
                "estado": "RECHAZADO",
                "observacion_resolucion": "  ",
            },
        )

        self.assertEqual(response.status_code, 400)
        app_module.db.client.rpc.assert_not_called()

    def csv_delivery(self, branch_id=7):
        return {
            "id_entrega": 23,
            "id_sucursal": branch_id,
            "fecha_entrega": "2026-07-14T12:30:00+00:00",
            "colaborador": {
                "rut": "11111111-1",
                "nombre": "Persona",
                "apellido": "Prueba",
            },
            "detalle_entrega": [{
                "cantidad": 1,
                "talla": "M",
                "producto_catalogo": {"nombre_item": "Polera"},
            }],
        }

    def test_delivery_receipts_use_authenticated_branch_and_include_selected_details(self):
        first = self.csv_delivery()
        first["sucursal"] = {"nombre_suc": "Sucursal Prueba"}
        first["motivo"] = "Reposicion"
        second = self.csv_delivery()
        second["id_entrega"] = 24
        second["colaborador"] = {"rut": "22222222-2", "nombre": "Otra", "apellido": "Persona"}
        second["sucursal"] = {"nombre_suc": "Sucursal Prueba"}
        second["motivo"] = None
        self.query.execute.return_value = SimpleNamespace(data=[second, first])

        with patch("reportlab.rl_config.pageCompression", 0):
            response = self.client.post(
                "/api/sucursal/comprobantes-entrega",
                headers=self.authorize_as(branch_id=7),
                json={"id_sucursal": 7, "id_entregas": [23, 24]},
            )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.headers["content-type"], "application/pdf")
        self.assertEqual(response.headers["cache-control"], "no-store")
        self.assertIn("attachment", response.headers["content-disposition"])
        self.assertEqual(response.content.count(b"Firma del trabajador"), 2)
        self.assertLess(response.content.find(b"Persona Prueba"), response.content.find(b"Otra Persona"))
        self.assertIn(b"Polera", response.content)
        self.query.eq.assert_any_call("id_sucursal", 7)
        self.query.in_.assert_called_once_with("id_entrega", [23, 24])
        self.query.insert.assert_not_called()
        self.query.update.assert_not_called()

    def test_delivery_receipts_reject_unauthorized_or_missing_deliveries(self):
        with patch.object(app_module, "registrar_evento_seguridad"):
            response = self.client.post(
                "/api/sucursal/comprobantes-entrega",
                headers=self.authorize_as(branch_id=7),
                json={"id_sucursal": 8, "id_entregas": [23]},
            )
        self.assertEqual(response.status_code, 403)
        app_module.db.client.table.assert_not_called()

        self.query.execute.return_value = SimpleNamespace(data=[])
        response = self.client.post(
            "/api/sucursal/comprobantes-entrega",
            headers=self.authorize_as(branch_id=7),
            json={"id_sucursal": 7, "id_entregas": [23]},
        )
        self.assertEqual(response.status_code, 404)

        self.query.execute.return_value = SimpleNamespace(data=[self.csv_delivery(branch_id=8)])
        response = self.client.post(
            "/api/sucursal/comprobantes-entrega",
            headers=self.authorize_as(branch_id=7),
            json={"id_sucursal": 7, "id_entregas": [23]},
        )
        self.assertEqual(response.status_code, 404)

    def test_delivery_receipts_reject_duplicate_and_incomplete_data(self):
        response = self.client.post(
            "/api/sucursal/comprobantes-entrega",
            headers=self.authorize_as(branch_id=7),
            json={"id_sucursal": 7, "id_entregas": [23, 23]},
        )
        self.assertEqual(response.status_code, 422)

        entrega = self.csv_delivery()
        entrega["sucursal"] = {"nombre_suc": "Sucursal"}
        entrega["detalle_entrega"] = []
        self.query.execute.return_value = SimpleNamespace(data=[entrega])
        response = self.client.post(
            "/api/sucursal/comprobantes-entrega",
            headers=self.authorize_as(branch_id=7),
            json={"id_sucursal": 7, "id_entregas": [23]},
        )
        self.assertEqual(response.status_code, 409)

    def test_csv_generation_uploads_private_object_and_uses_authenticated_user(self):
        self.query.insert.return_value = self.query
        self.query.execute.side_effect = [
            SimpleNamespace(data=[self.csv_delivery()]),
            SimpleNamespace(data=[{"id_csv": 12}]),
            SimpleNamespace(data=[]),
            SimpleNamespace(data=[]),
        ]
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket

        response = self.client.post(
            "/api/sucursal/csv-entregas/generar",
            headers=self.authorize_as(branch_id=7),
            json={"id_entregas": [23], "id_sucursal": 7, "id_usuario": "spoofed-user"},
        )

        self.assertEqual(response.status_code, 200)
        upload_path, content, options = storage_bucket.upload.call_args.args
        self.assertTrue(upload_path.startswith("sucursales/7/CSV-"))
        self.assertTrue(content.startswith(b"\xef\xbb\xbf"))
        self.assertEqual(options["content-type"], "text/csv")
        inserted = self.query.insert.call_args.args[0]
        self.assertEqual(inserted["id_usuario_genera"], "test-user-id")
        self.assertEqual(inserted["ruta_archivo"], f"storage://csv-entregas/{upload_path}")
        self.assertEqual(response.json()["cantidad_registros"], 1)

    def test_csv_generation_removes_uploaded_object_if_metadata_insert_fails(self):
        self.query.insert.return_value = self.query
        self.query.execute.side_effect = [
            SimpleNamespace(data=[self.csv_delivery()]),
            RuntimeError("database unavailable"),
        ]
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket

        with patch.object(app_module, "registrar_evento_seguridad"):
            response = self.client.post(
                "/api/sucursal/csv-entregas/generar",
                headers=self.authorize_as(branch_id=7),
                json={"id_entregas": [23], "id_sucursal": 7, "id_usuario": "test-user-id"},
            )

        self.assertEqual(response.status_code, 500)
        storage_bucket.remove.assert_called_once()

    def test_csv_upload_failure_attempts_cleanup_without_registering_metadata(self):
        self.query.execute.return_value = SimpleNamespace(data=[self.csv_delivery()])
        storage_bucket = Mock()
        storage_bucket.upload.side_effect = RuntimeError("storage unavailable")
        app_module.db.client.storage.from_.return_value = storage_bucket

        with patch.object(app_module, "registrar_evento_seguridad"):
            response = self.client.post(
                "/api/sucursal/csv-entregas/generar",
                headers=self.authorize_as(branch_id=7),
                json={"id_entregas": [23], "id_sucursal": 7, "id_usuario": "test-user-id"},
            )

        self.assertEqual(response.status_code, 500)
        storage_bucket.remove.assert_called_once()
        self.query.insert.assert_not_called()

    def test_csv_generation_rejects_delivery_from_another_branch(self):
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket
        self.query.execute.return_value = SimpleNamespace(data=[self.csv_delivery(branch_id=8)])

        with patch.object(app_module, "registrar_evento_seguridad"):
            response = self.client.post(
                "/api/sucursal/csv-entregas/generar",
                headers=self.authorize_as(branch_id=7),
                json={"id_entregas": [23], "id_sucursal": 7, "id_usuario": "test-user-id"},
            )

        self.assertEqual(response.status_code, 403)
        storage_bucket.upload.assert_not_called()

    def test_csv_download_streams_storage_object_through_authenticated_api(self):
        folio = "CSV-20260714-123000-ab12cd34"
        self.query.execute.return_value = SimpleNamespace(data=[{
            "folio": folio,
            "id_sucursal": 7,
            "fecha_expiracion": "2099-07-14T12:30:00+00:00",
            "ruta_archivo": f"storage://csv-entregas/sucursales/7/{folio}.csv",
        }])
        storage_bucket = Mock()
        storage_bucket.download.return_value = b"\xef\xbb\xbffolio\n"
        app_module.db.client.storage.from_.return_value = storage_bucket

        response = self.client.get(
            f"/api/sucursal/csv-entregas/descargar/{folio}",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.content, b"\xef\xbb\xbffolio\n")
        self.assertEqual(response.headers["content-type"], "text/csv; charset=utf-8")
        storage_bucket.download.assert_called_once_with(f"sucursales/7/{folio}.csv")

    def test_csv_download_rejects_another_branch_before_storage_access(self):
        self.query.execute.return_value = SimpleNamespace(data=[{
            "folio": "CSV-20260714-123000-ab12cd34",
            "id_sucursal": 8,
            "fecha_expiracion": "2099-07-14T12:30:00+00:00",
            "ruta_archivo": "storage://csv-entregas/sucursales/8/file.csv",
        }])
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket

        with patch.object(app_module, "registrar_evento_seguridad"):
            response = self.client.get(
                "/api/sucursal/csv-entregas/descargar/CSV-20260714-123000-ab12cd34",
                headers=self.authorize_as(branch_id=7),
            )

        self.assertEqual(response.status_code, 403)
        storage_bucket.download.assert_not_called()

    def test_expired_csv_removes_storage_object_before_marking_expired(self):
        folio = "CSV-20260714-123000-ab12cd34"
        self.query.update.return_value = self.query
        self.query.execute.side_effect = [
            SimpleNamespace(data=[{
                "folio": folio,
                "id_csv": 12,
                "id_sucursal": 7,
                "fecha_expiracion": "2020-07-14T12:30:00+00:00",
                "ruta_archivo": f"storage://csv-entregas/sucursales/7/{folio}.csv",
            }]),
            SimpleNamespace(data=[]),
        ]
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket

        response = self.client.get(
            f"/api/sucursal/csv-entregas/descargar/{folio}",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 410)
        storage_bucket.remove.assert_called_once_with([f"sucursales/7/{folio}.csv"])
        self.query.update.assert_called_once_with({"estado": "EXPIRADO"})

    def test_csv_deletion_removes_storage_object_and_registry(self):
        folio = "CSV-20260714-123000-ab12cd34"
        self.query.delete.return_value = self.query
        self.query.execute.return_value = SimpleNamespace(data=[{
            "folio": folio,
            "id_sucursal": 7,
            "ruta_archivo": f"storage://csv-entregas/sucursales/7/{folio}.csv",
        }])
        storage_bucket = Mock()
        app_module.db.client.storage.from_.return_value = storage_bucket

        response = self.client.delete(
            f"/api/sucursal/csv-entregas/eliminar/{folio}",
            headers=self.authorize_as(branch_id=7),
        )

        self.assertEqual(response.status_code, 200)
        storage_bucket.remove.assert_called_once_with([f"sucursales/7/{folio}.csv"])
        self.query.delete.assert_called_once_with()
        self.assertEqual(self.query.execute.call_count, 2)


    # ==========================================
    # TESTS: POST /api/logout y POST /api/refresh-token
    # ==========================================

    def test_logout_requires_auth_token(self):
        """Sin Authorization header el endpoint debe devolver 401."""
        response = self.client.post("/api/logout")
        self.assertEqual(response.status_code, 401)

    def test_logout_calls_supabase_and_returns_success(self):
        """Logout exitoso: llama a Supabase y devuelve status=success."""
        mock_resp = Mock()
        mock_resp.status_code = 204
        with patch.object(app_module.db, "logout_supabase_session", return_value=True) as mock_logout:
            response = self.client.post(
                "/api/logout",
                headers=self.authorize_as(),
            )
        self.assertEqual(response.status_code, 200)
        body = response.json()
        self.assertEqual(body["status"], "success")
        self.assertIn("token de acceso", body["mensaje"])
        mock_logout.assert_called_once()

    def test_logout_reports_server_failure_when_supabase_fails(self):
        """Logout expone el fallo remoto para que la UI pueda advertirlo y limpiar localmente."""
        with patch.object(app_module.db, "logout_supabase_session", return_value=False):
            with patch.object(app_module, "registrar_evento_seguridad"):
                response = self.client.post(
                    "/api/logout",
                    headers=self.authorize_as(),
                )
        self.assertEqual(response.status_code, 502)
        self.assertIn("refresh token podría seguir activo", response.json()["detail"])

    def test_refresh_token_returns_new_tokens_on_success(self):
        """Refresh exitoso: devuelve access_token y refresh_token nuevos."""
        fake_result = SimpleNamespace(
            access_token="new-access-token",
            refresh_token="new-refresh-token",
            expires_in=3600,
        )
        with patch.object(app_module.db, "refresh_supabase_token", return_value=fake_result) as mock_refresh:
            response = self.client.post(
                "/api/refresh-token",
                json={"refresh_token": "old-refresh-token"},
            )
        self.assertEqual(response.status_code, 200)
        body = response.json()
        self.assertEqual(body["access_token"], "new-access-token")
        self.assertEqual(body["refresh_token"], "new-refresh-token")
        self.assertEqual(body["expires_in"], 3600)
        mock_refresh.assert_called_once_with("old-refresh-token")

    def test_refresh_token_returns_401_when_supabase_rejects(self):
        """Refresh fallido: Supabase rechaza el token → endpoint devuelve 401."""
        with patch.object(
            app_module.db,
            "refresh_supabase_token",
            side_effect=app_module.RefreshError("invalid"),
        ):
            response = self.client.post(
                "/api/refresh-token",
                json={"refresh_token": "expired-refresh-token"},
            )
        self.assertEqual(response.status_code, 401)
        self.assertIn("inválido", response.json()["detail"])

    def test_refresh_token_returns_503_for_temporary_auth_failure(self):
        with patch.object(
            app_module.db,
            "refresh_supabase_token",
            side_effect=app_module.RefreshError("network"),
        ):
            response = self.client.post(
                "/api/refresh-token",
                json={"refresh_token": "still-valid-refresh-token"},
            )

        self.assertEqual(response.status_code, 503)
        self.assertIn("temporal", response.json()["detail"])

    def test_refresh_helper_classifies_invalid_token_response(self):
        response = Mock(status_code=400)
        with patch("database.httpx.post", return_value=response):
            with self.assertRaises(app_module.RefreshError) as error:
                app_module.db.refresh_supabase_token("invalid-refresh-token")

        self.assertEqual(error.exception.kind, "invalid")

    def test_refresh_helper_classifies_timeout_as_transient(self):
        with patch(
            "database.httpx.post",
            side_effect=httpx.TimeoutException("timeout"),
        ):
            with self.assertRaises(app_module.RefreshError) as error:
                app_module.db.refresh_supabase_token("valid-refresh-token")

        self.assertEqual(error.exception.kind, "network")

    def test_ajuste_solicitud_uses_authenticated_user_and_count_snapshot(self):
        headers = self.authorize_as()
        self.rpc.execute.return_value = SimpleNamespace(data={"status": "success", "id_solicitud": 4})
        response = self.client.post(
            "/api/sucursal/7/ajustes-inventario",
            headers=headers,
            json={"id_stock": 3, "cantidad_sistema": 8, "version_conteo": 2,
                  "cantidad_contada": 0, "motivo": " Conteo físico "},
        )
        self.assertEqual(response.status_code, 200)
        app_module.db.client.rpc.assert_called_once_with("solicitar_ajuste_inventario", {
            "p_clave": self.idempotency_key, "p_id_stock": 3, "p_id_sucursal": 7,
            "p_id_usuario": "test-user-id", "p_cantidad_sistema": 8,
            "p_version_conteo": 2, "p_cantidad_contada": 0, "p_motivo": "Conteo físico",
        })

    def test_ajuste_rejects_other_branch_and_empty_reason(self):
        headers = self.authorize_as()
        data = {"id_stock": 3, "cantidad_sistema": 8, "version_conteo": 2,
                "cantidad_contada": 4, "motivo": "Conteo"}
        self.assertEqual(self.client.post("/api/sucursal/8/ajustes-inventario", headers=headers, json=data).status_code, 403)
        data["motivo"] = "   "
        self.assertEqual(self.client.post("/api/sucursal/7/ajustes-inventario", headers=headers, json=data).status_code, 422)
        app_module.db.client.rpc.assert_not_called()

    def test_ajuste_resolution_requires_admin_and_reports_stale_stock(self):
        from postgrest.exceptions import APIError

        data = {"estado": "APROBADA", "observacion_resolucion": ""}
        headers = self.authorize_as()
        self.assertEqual(self.client.put("/api/superadmin/ajustes-inventario/4/resolver", headers=headers, json=data).status_code, 403)
        app_module.db.client.rpc.assert_not_called()
        headers = self.authorize_as(role="admin")
        self.rpc.execute.side_effect = APIError({"code": "P0001", "message": "El stock cambió desde el conteo."})
        response = self.client.put("/api/superadmin/ajustes-inventario/4/resolver", headers=headers, json=data)
        self.assertEqual(response.status_code, 409)
        self.assertIn("stock cambió", response.json()["detail"])

    def test_ajuste_listing_is_scoped_to_authorized_branch(self):
        headers = self.authorize_as()
        response = self.client.get("/api/sucursal/7/ajustes-inventario?offset=20&limit=10", headers=headers)
        self.assertEqual(response.status_code, 200)
        self.query.eq.assert_called_once_with("id_sucursal", 7)
        self.query.range.assert_called_once_with(20, 29)

    def test_refresh_token_rejects_empty_body(self):
        """Body vacío o campo ausente → 422 Unprocessable Entity."""
        response = self.client.post("/api/refresh-token", json={})
        self.assertEqual(response.status_code, 422)

    def test_refresh_token_rejects_whitespace_only(self):
        """Refresh token solo con espacios → 422 (campo requerido no vacío)."""
        with patch.object(app_module.db, "refresh_supabase_token", return_value=None):
            response = self.client.post(
                "/api/refresh-token",
                json={"refresh_token": "   "},
            )
        # El endpoint valida que no sea solo espacios → 422
        self.assertEqual(response.status_code, 422)


class SupabaseTransportTests(unittest.TestCase):
    def test_windows_client_uses_http1_and_keeps_database_and_storage_auth(self):
        import database
        from supabase import create_client

        requests = []
        real_http_client = httpx.Client

        def responder(request):
            requests.append(request)
            if request.url.path == "/rest/v1/sucursal_usuaria":
                return httpx.Response(200, json=[{"id_suc": 1}])
            if request.url.path == "/storage/v1/object/list/csv-entregas":
                return httpx.Response(200, json=[])
            return httpx.Response(404)

        def client_factory(**kwargs):
            self.assertFalse(kwargs["http2"])
            return real_http_client(transport=httpx.MockTransport(responder), **kwargs)

        environment = {
            "SUPABASE_URL": "https://example.supabase.co",
            "SUPABASE_KEY": "test-anon-key",
            "SUPABASE_SERVICE_ROLE_KEY": "test-service-role-key",
        }
        with patch.dict(os.environ, environment), \
             patch.object(database, "sys", SimpleNamespace(platform="win32")), \
             patch.object(database, "create_client", create_client), \
             patch.object(database.httpx, "Client", side_effect=client_factory):
            manager = database.SupabaseManager()
            try:
                result = manager.client.table("sucursal_usuaria").select("id_suc").execute()
                objects = manager.client.storage.from_("csv-entregas").list("")
            finally:
                manager.client.options.httpx_client.close()

        self.assertEqual(result.data, [{"id_suc": 1}])
        self.assertEqual(objects, [])
        self.assertEqual(len(requests), 2)
        for request in requests:
            self.assertEqual(request.headers["apikey"], "test-service-role-key")
            self.assertEqual(request.headers["authorization"], "Bearer test-service-role-key")


if __name__ == "__main__":
    unittest.main()
