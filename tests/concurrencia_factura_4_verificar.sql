-- Solo Testeo; ejecutar cuando ambas sesiones hayan terminado.
do $test$
declare
  v_conteo bigint;
  v_producto integer;
begin
  select p.id_producto, c.id into strict v_producto, v_conteo
  from public.producto_catalogo p join public.conteo_inicial_conciliacion c on c.id_producto = p.id_producto
  where p.nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026'
    and c.clave_inicio = '10605e70-e13e-456c-9575-7fd27103a014'::uuid and c.estado = 'APROBADO';
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS'
     or (select cantidad_disponible from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA') is distinct from 10
     or exists (select 1 from public.conciliacion_factura_efecto)
     or exists (select 1 from public.factura_ingreso where correlativo_factura = 1782234901)
     or exists (select 1 from public.api_idempotency_request
                where idempotency_key = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from public.factura_comprobante_intento
                where clave = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from storage.objects
                where bucket_id = 'facturas-comprobantes'
                  and name like '%/aef54a3d-4046-44fe-a565-8d3e360fc153/%') then
    raise exception 'La factura ficticia o sus efectos no se revirtieron completamente.';
  end if;
end;
$test$;
select 'Corte sin cambios y factura revertida verificados' as resultado;
