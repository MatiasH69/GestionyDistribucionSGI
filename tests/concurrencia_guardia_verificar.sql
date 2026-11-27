-- Solo Testeo; ejecutar cuando ambas pruebas de concurrencia hayan terminado.
do $test$
declare
  v_producto integer;
  v_colaborador integer;
  v_aprobado bigint;
  v_pendiente bigint;
  v_corte public.conciliacion_corte_guardia%rowtype;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026';
  select id_colaborador into strict v_colaborador from public.colaborador
  where rut = 'QA-GUARDIA-2026';
  select id into strict v_aprobado from public.conteo_inicial_conciliacion
  where id_producto = v_producto and talla = 'QA-GUARDIA-A-2026' and estado = 'APROBADO';
  select id into strict v_pendiente from public.conteo_inicial_conciliacion
  where id_producto = v_producto and talla = 'QA-GUARDIA-B-2026' and estado = 'PENDIENTE';
  select * into strict v_corte from public.conciliacion_corte_guardia where id_conteo = v_aprobado;
  if public.consultar_guardia_conciliacion(v_aprobado) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
     or public.consultar_guardia_conciliacion(v_pendiente) ->> 'estado' is distinct from 'NO_APROBADO'
     or exists (select 1 from public.conciliacion_corte_guardia where id_conteo = v_pendiente)
     or (select cantidad_disponible from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_producto and talla = 'QA-GUARDIA-A-2026') is distinct from 9
     or (select cantidad_disponible from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_producto and talla = 'QA-GUARDIA-B-2026') is distinct from 9
     or (select cantidad_en_uso from public.colaborador_stock_dotacion
         where id_colaborador = v_colaborador and id_producto = v_producto
           and talla = 'QA-GUARDIA-A-2026') is distinct from 2
     or not exists (
       select 1 from public.conciliacion_cambio_observado s
       join public.conciliacion_cambio_observado d on d.transaccion = s.transaccion
       where s.id_producto = v_producto and s.talla = 'QA-GUARDIA-A-2026'
         and s.componente = 'STOCK' and s.variacion = -1
         and d.id_producto = v_producto and d.talla = s.talla
         and d.componente = 'DOTACION' and d.id_colaborador = v_colaborador and d.variacion = -1
         and s.transaccion < v_corte.transaccion
         and not txid_visible_in_snapshot(s.transaccion, v_corte.instantanea_transacciones)
     ) then
    raise exception 'Los resultados persistidos no coinciden con las pruebas de concurrencia.';
  end if;
end;
$test$;
select 'Resultados de concurrencia persistidos y verificados' as resultado;
