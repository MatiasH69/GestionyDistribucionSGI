-- Solo Testeo, cuando ambas sesiones hayan terminado.
-- Conserva el producto ficticio previo y lo vuelve a dejar inactivo.
begin;
set local lock_timeout = '10s';
lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion,
  public.conteo_inicial_conciliacion, public.conciliacion_cambio_observado,
  public.conciliacion_corte_guardia, public.conciliacion_factura_efecto in access exclusive mode;
do $test$
declare
  v_producto integer;
  v_conteo bigint;
begin
  if not exists (
    select 1 from pg_catalog.pg_proc p
    where p.oid = to_regprocedure('public.registrar_factura_completa_sin_clasificacion(uuid,uuid,text,jsonb)')
      and not p.prosecdef
      and md5(replace(p.prosrc, E'\r\n', E'\n')) = '306fdaf609a445a98adfa02ed603ca6e'
  ) then
    raise exception 'La función original cambió; no se realizó la limpieza.';
  end if;
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and categoria = 'Prueba'
    and talla = 'UNICA' and activo = true;
  select id into strict v_conteo from public.conteo_inicial_conciliacion
  where clave_inicio = '10605e70-e13e-456c-9575-7fd27103a014'::uuid
    and id_producto = v_producto and id_sucursal = 11 and talla = 'UNICA';
  if (select count(*) from public.conteo_inicial_conciliacion where id_producto = v_producto) <> 1
     or (select count(*) from public.inventario_stock where id_producto = v_producto) <> 1
     or not exists (select 1 from public.inventario_stock
                    where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA'
                      and cantidad_disponible = 10)
     or exists (select 1 from public.colaborador_stock_dotacion where id_producto = v_producto)
     or exists (select 1 from public.detalle_factura where id_producto = v_producto)
     or exists (select 1 from public.conciliacion_cambio_observado
                where id_producto is distinct from v_producto)
     or exists (select 1 from public.conciliacion_corte_guardia where id_conteo <> v_conteo)
     or exists (select 1 from public.conciliacion_factura_efecto)
     or exists (select 1 from public.factura_ingreso where correlativo_factura = 1782234901)
     or exists (select 1 from public.api_idempotency_request
                where idempotency_key = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from public.factura_comprobante_intento
                where clave = 'aef54a3d-4046-44fe-a565-8d3e360fc153'::uuid)
     or exists (select 1 from storage.objects where bucket_id = 'facturas-comprobantes'
                and name like '%/aef54a3d-4046-44fe-a565-8d3e360fc153/%') then
    raise exception 'Los fixtures o la guardia contienen datos inesperados; no se realizó la limpieza.';
  end if;
  delete from public.conciliacion_corte_guardia where id_conteo = v_conteo;
  delete from public.conteo_inicial_conciliacion where id = v_conteo;
  delete from public.inventario_stock where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
  update public.producto_catalogo set activo = false where id_producto = v_producto;
end;
$test$;
drop function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb);
alter function public.registrar_factura_completa_sin_clasificacion(uuid, uuid, text, jsonb)
  rename to registrar_factura_completa_idempotente;
drop trigger conciliacion_observar_stock on public.inventario_stock;
drop trigger conciliacion_observar_dotacion on public.colaborador_stock_dotacion;
drop trigger conciliacion_observar_traslado on public.colaborador;
drop trigger conciliacion_observar_colaborador_eliminado on public.colaborador;
drop trigger conciliacion_observar_stock_truncado on public.inventario_stock;
drop trigger conciliacion_observar_dotacion_truncada on public.colaborador_stock_dotacion;
drop trigger conciliacion_observar_colaboradores_truncados on public.colaborador;
drop trigger conciliacion_registrar_corte_guardia on public.conteo_inicial_conciliacion;
drop function public.consultar_guardia_conciliacion(bigint);
drop function public.conciliacion_registrar_corte_guardia();
drop function public.conciliacion_registrar_cambio_observado();
drop table public.conciliacion_factura_efecto;
drop table public.conciliacion_corte_guardia;
drop table public.conciliacion_cambio_observado;
commit;
select 'Función original restaurada y guardia temporal retirada' as resultado;
