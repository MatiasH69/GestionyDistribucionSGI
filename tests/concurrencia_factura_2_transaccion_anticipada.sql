-- Sesión 1: ejecutar primero; iniciar el archivo 3 en otra pestaña durante los primeros 15 segundos.
-- La factura y los metadatos de su comprobante se revierten; no se suben archivos.
begin;
set local statement_timeout = '90s';
do $test$
declare
  v_producto integer;
  v_usuario uuid;
  v_conteo bigint;
  v_transaccion bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
  v_clave uuid := 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid;
  v_huella text := repeat('a', 64);
  v_sha text := repeat('b', 64);
  v_ruta text;
  v_datos jsonb;
  v_resultado jsonb;
  v_estado jsonb;
  v_inicio timestamptz;
begin
  select p.id_producto, c.id, c.id_usuario_inicia into strict v_producto, v_conteo, v_usuario
  from public.producto_catalogo p
  join public.conteo_inicial_conciliacion c on c.id_producto = p.id_producto
  where p.nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026'
    and c.clave_inicio = '10605e70-e13e-456c-9575-7fd27103a014'::uuid and c.estado = 'PENDIENTE';
  v_transaccion := txid_current();
  v_ruta := format('%s/%s/%s.pdf', v_usuario, v_clave, v_sha);
  v_datos := jsonb_build_object(
    'correlativo_factura', 1782234901, 'rut_proveedor', '12.345.678-5',
    'nombre_proveedor', 'QA-CONCILIACION-FACTURA', 'id_sucursal', 11,
    'fecha_emision', '2026-01-01', 'total_impreso', 500,
    'comprobante_path', v_ruta, 'comprobante_tipo', 'application/pdf', 'comprobante_sha256', v_sha,
    'items', jsonb_build_array(jsonb_build_object(
      'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 5, 'precio_unitario', 100
    ))
  );
  perform pg_sleep(15);
  perform public.reservar_comprobante_factura(v_clave, v_usuario, 11, v_huella, v_ruta);
  insert into storage.objects (bucket_id, name) values ('facturas-comprobantes', v_ruta);
  v_inicio := clock_timestamp();
  perform pg_catalog.set_config('role', 'service_role', true);
  v_resultado := public.registrar_factura_completa_idempotente(v_clave, v_usuario, v_huella, v_datos);
  perform pg_catalog.set_config('role', 'none', true);
  if clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'La factura no esperó el corte; repetir la prueba coordinada.';
  end if;
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_conteo;
  v_estado := public.consultar_guardia_conciliacion(v_conteo);
  if v_transaccion >= v_corte.transaccion
     or txid_visible_in_snapshot(v_transaccion, v_corte.instantanea_transacciones)
     or v_estado ->> 'estado' is distinct from 'MOVIMIENTOS_CLASIFICADOS'
     or (v_estado ->> 'variacion_facturas')::bigint is distinct from 5
     or (v_estado ->> 'stock_teorico')::bigint is distinct from 14
     or (v_estado ->> 'stock_sistema')::bigint is distinct from 15
     or (v_estado ->> 'diferencia_stock')::bigint is distinct from 1
     or not exists (select 1 from public.conciliacion_factura_efecto
                    where id_factura = (v_resultado ->> 'id_factura')::integer
                      and id_producto = v_producto and cantidad = 5) then
    raise exception 'No se clasificó correctamente la factura posterior al corte: %', v_estado;
  end if;
end;
$test$;
rollback;
select 'Factura concurrente clasificada y revertida' as resultado;
