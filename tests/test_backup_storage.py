import io
import json
import shutil
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import Mock

from tools.backup_storage import (
    _cifrar_respaldo,
    calcular_sha256,
    ejecutar_respaldo,
    listar_objetos_recursivo,
    restaurar_respaldo,
    verificar_respaldo,
)


class TestBackupStorage(unittest.TestCase):
    password = "test-passphrase-long-enough"

    def setUp(self):
        self.temp_dir = Path(tempfile.mkdtemp())
        self.mock_db = Mock()
        self.mock_db._url = "https://mockproject.supabase.co"
        self.mock_storage = Mock()
        self.mock_bucket = Mock()
        self.mock_storage.from_.return_value = self.mock_bucket
        self.mock_db.client.storage = self.mock_storage

    def tearDown(self):
        shutil.rmtree(self.temp_dir, ignore_errors=True)

    def _crear_backup(self, contenido=b"folio,cantidad\nCSV-1,5\n", file_name="entrega.csv"):
        self.mock_bucket.list.side_effect = [
            [{"name": "sucursales", "id": None, "metadata": None}],
            [{"name": file_name, "id": "id1", "metadata": {"size": len(contenido)}}],
        ]
        self.mock_bucket.download.return_value = contenido
        resultado = ejecutar_respaldo(
            self.mock_db,
            bucket="csv-entregas",
            directorio_salida=self.temp_dir,
            password=self.password,
        )
        return Path(resultado["ruta_respaldo"])

    def test_calcular_sha256(self):
        self.assertEqual(
            calcular_sha256(b"hola mundo"),
            "0b894166d3336435c800bea36ff21b29eaa801a52f584c006c49289a0dcf6e2f",
        )

    def test_listing_paginates_beyond_storage_default_limit(self):
        first_page = [
            {"name": f"{number:03}.csv", "id": str(number), "metadata": {}}
            for number in range(100)
        ]
        second_page = [{"name": "100.csv", "id": "100", "metadata": {}}]
        self.mock_bucket.list.side_effect = [first_page, second_page, []]

        paths = listar_objetos_recursivo(self.mock_db, "csv-entregas")

        self.assertEqual(len(paths), 101)
        self.assertEqual(paths[-1], "100.csv")
        self.assertEqual(
            [call.kwargs["options"]["offset"] for call in self.mock_bucket.list.call_args_list],
            [0, 100],
        )

    def test_listing_recurses_into_storage_folders(self):
        self.mock_bucket.list.side_effect = [
            [{"name": "sucursales", "id": None, "metadata": None}],
            [{"name": "entrega.csv", "id": "id1", "metadata": {"size": 1}}],
        ]

        paths = listar_objetos_recursivo(self.mock_db, "csv-entregas")

        self.assertEqual(paths, ["sucursales/entrega.csv"])
        self.assertEqual(
            [call.args[0] for call in self.mock_bucket.list.call_args_list],
            ["", "sucursales"],
        )

    def test_backup_is_encrypted_and_verifiable(self):
        backup_path = self._crear_backup()

        self.assertTrue(backup_path.name.endswith(".zip.enc"))
        self.assertEqual(backup_path.read_bytes()[:8], b"SGISTOR1")
        self.assertEqual(list(self.temp_dir.iterdir()), [backup_path])
        self.assertEqual(
            verificar_respaldo(backup_path, self.password),
            {
                "status": "success",
                "total_esperado": 1,
                "verificados_correctos": 1,
                "errores": [],
            },
        )

    def test_wrong_password_and_tampered_backup_fail_verification(self):
        backup_path = self._crear_backup()

        wrong_password = verificar_respaldo(backup_path, "wrong-password-long")
        self.assertEqual(wrong_password["status"], "error")

        corrupted_path = self.temp_dir / "corrupted.zip.enc"
        corrupted = bytearray(backup_path.read_bytes())
        corrupted[-1] ^= 0x01
        corrupted_path.write_bytes(corrupted)
        self.assertEqual(
            verificar_respaldo(corrupted_path, self.password)["status"],
            "error",
        )

    def test_restore_defaults_to_dry_run_and_does_not_overwrite_existing_objects(self):
        backup_path = self._crear_backup()

        dry_run = restaurar_respaldo(
            self.mock_db,
            backup_path,
            password=self.password,
        )
        self.assertTrue(dry_run["dry_run"])
        self.mock_bucket.upload.assert_not_called()

        restored = restaurar_respaldo(
            self.mock_db,
            backup_path,
            password=self.password,
            dry_run=False,
        )
        self.assertFalse(restored["dry_run"])
        self.mock_bucket.upload.assert_called_once_with(
            "sucursales/entrega.csv",
            b"folio,cantidad\nCSV-1,5\n",
            {"content-type": "text/csv", "upsert": "false"},
        )

    def test_restore_preserves_common_private_file_content_types(self):
        for file_name, expected_type in (
            ("comprobante.pdf", "application/pdf"),
            ("comprobante.jpg", "image/jpeg"),
            ("comprobante.png", "image/png"),
        ):
            with self.subTest(file_name=file_name):
                self.mock_bucket.upload.reset_mock()
                backup_path = self._crear_backup(b"contenido-ficticio", file_name)
                restored = restaurar_respaldo(
                    self.mock_db,
                    backup_path,
                    password=self.password,
                    bucket_destino="facturas-comprobantes",
                    dry_run=False,
                )
                self.assertEqual(restored["total_restaurados"], 1)
                self.assertEqual(
                    self.mock_bucket.upload.call_args.args[2],
                    {"content-type": expected_type, "upsert": "false"},
                )

    def test_restore_unknown_extensions_use_safe_binary_content_type(self):
        backup_path = self._crear_backup(b"contenido", "objeto.bin")
        restaurar_respaldo(
            self.mock_db,
            backup_path,
            password=self.password,
            dry_run=False,
        )
        self.assertEqual(
            self.mock_bucket.upload.call_args.args[2]["content-type"],
            "application/octet-stream",
        )

    def test_restore_overwrite_requires_explicit_option(self):
        backup_path = self._crear_backup()

        restaurar_respaldo(
            self.mock_db,
            backup_path,
            password=self.password,
            dry_run=False,
            overwrite=True,
        )

        self.mock_bucket.upload.assert_called_once()
        self.assertEqual(
            self.mock_bucket.upload.call_args.args[2]["upsert"],
            "true",
        )

    def test_restore_rejects_different_project_unless_explicitly_allowed(self):
        backup_path = self._crear_backup()
        self.mock_db._url = "https://different-project.supabase.co"

        with self.assertRaisesRegex(ValueError, "no coincide"):
            restaurar_respaldo(
                self.mock_db,
                backup_path,
                password=self.password,
            )
        self.mock_bucket.upload.assert_not_called()

        result = restaurar_respaldo(
            self.mock_db,
            backup_path,
            password=self.password,
            allow_different_project=True,
        )
        self.assertTrue(result["dry_run"])

    def test_manifest_path_traversal_is_rejected(self):
        manifest = {
            "version": "1.0",
            "tipo": "supabase_storage_backup",
            "bucket": "csv-entregas",
            "supabase_host": "mockproject.supabase.co",
            "total_archivos": 1,
            "total_bytes": 1,
            "archivos": [{
                "path": "../outside.csv",
                "size_bytes": 1,
                "sha256": calcular_sha256(b"x"),
            }],
        }
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            archive.writestr("manifest.json", json.dumps(manifest))
            archive.writestr("files/../outside.csv", b"x")
        backup_path = self.temp_dir / "path-traversal.zip.enc"
        backup_path.write_bytes(_cifrar_respaldo(buffer.getvalue(), self.password))

        result = verificar_respaldo(backup_path, self.password)
        self.assertEqual(result["status"], "error")
        self.assertIn("ruta de objeto no válida", result["errores"][0])


if __name__ == "__main__":
    unittest.main()
