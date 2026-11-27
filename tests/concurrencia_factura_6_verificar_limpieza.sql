-- Solo Testeo; ejecutar después de retirar la guardia temporal.
do $test$
declare
  v_producto integer;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and categoria = 'Prueba'
    and talla = 'UNICA' and activo = false;
  if to_regclass('public.conciliacion_cambio_observado') is not null
     or to_regclass('public.conciliacion_corte_guardia') is not null
     or to_regclass('public.conciliacion_factura_efecto') is not null
     or to_regprocedure('public.registrar_factura_completa_sin_clasificacion(uuid,uuid,text,jsonb)') is not null
     or to_regprocedure('public.consultar_guardia_conciliacion(bigint)') is not null
     or not exists (
       select 1 from pg_catalog.pg_proc p
       where p.oid = to_regprocedure('public.registrar_factura_completa_idempotente(uuid,uuid,text,jsonb)')
         and not p.prosecdef
         and md5(replace(p.prosrc, E'\r\n', E'\n')) = '306fdaf609a445a98adfa02ed603ca6e'
     )
     or has_function_privilege('authenticated', 'public.registrar_factura_completa_idempotente(uuid,uuid,text,jsonb)', 'EXECUTE')
     or not has_function_privilege('service_role', 'public.registrar_factura_completa_idempotente(uuid,uuid,text,jsonb)', 'EXECUTE')
     or exists (select 1 from public.inventario_stock where id_producto = v_producto)
     or exists (select 1 from public.conteo_inicial_conciliacion
                where id_producto = v_producto or clave_inicio = '10605e70-e13e-456c-9575-7fd27103a014'::uuid)
     or exists (select 1 from public.detalle_factura where id_producto = v_producto)
     or exists (select 1 from public.factura_ingreso where correlativo_factura = 1782234901)
     or exists (select 1 from public.api_idempotency_request
                where idempotency_key = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from public.factura_comprobante_intento
                where clave = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from storage.objects where bucket_id = 'facturas-comprobantes'
                and name like '%/aef54a3d-4046-44fe-a565-8d3e360fc153/%') then
    raise exception 'No se restauró la función o persisten fixtures de la prueba de factura.';
  end if;
end;
$test$;
select 'Función original y limpieza verificadas' as resultado;
