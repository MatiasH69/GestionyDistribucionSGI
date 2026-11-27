-- Solo Testeo sin actividad, cuando ambas sesiones hayan terminado.
begin;
set local lock_timeout = '10s';
lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion,
  public.conteo_inicial_conciliacion, public.conciliacion_cambio_observado,
  public.conciliacion_corte_guardia, public.transferencia_colaborador_solicitud in access exclusive mode;
do $test$
declare
  v_producto integer;
  v_colaborador integer;
  v_destino integer;
begin
  select id_producto into strict v_producto from public.producto_catalogo
  where nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and categoria = 'Prueba'
    and talla = 'UNICA' and activo = true;
  select id_colaborador into strict v_colaborador from public.colaborador
  where rut = 'QA-CONC-CORTE-TRASLADO' and nombre = 'QA Corte'
    and apellido = 'Temporal' and id_sucursal = 11;
  select id_sucursal_destino into strict v_destino from public.transferencia_colaborador_solicitud
  where id_colaborador = v_colaborador and id_sucursal_origen = 11
    and motivo = 'QA-CONC-CORTE-TRASLADO' and estado = 'PENDIENTE';
  if (select count(*) from public.transferencia_colaborador_solicitud where id_colaborador = v_colaborador) <> 1
     or (select count(*) from public.conteo_inicial_conciliacion where id_producto = v_producto) <> 2
     or not exists (select 1 from public.conteo_inicial_conciliacion
                    where id_producto = v_producto and id_sucursal = 11 and talla = 'UNICA'
                      and clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid)
     or not exists (select 1 from public.conteo_inicial_conciliacion
                    where id_producto = v_producto and id_sucursal = v_destino and talla = 'UNICA'
                      and clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid)
     or (select count(*) from public.inventario_stock where id_producto = v_producto) <> 2
     or not exists (select 1 from public.inventario_stock where id_producto = v_producto
                    and id_sucursal = 11 and talla = 'UNICA' and cantidad_disponible = 10)
     or not exists (select 1 from public.inventario_stock where id_producto = v_producto
                    and id_sucursal = v_destino and talla = 'UNICA' and cantidad_disponible = 0)
     or (select count(*) from public.colaborador_stock_dotacion
         where id_producto = v_producto or id_colaborador = v_colaborador) <> 1
     or not exists (select 1 from public.colaborador_stock_dotacion
                    where id_colaborador = v_colaborador and id_producto = v_producto
                      and talla = 'UNICA' and cantidad_en_uso = 3)
     or exists (select 1 from public.colaborador_movimiento where id_colaborador = v_colaborador)
     or exists (select 1 from public.entrega_insumo where id_colaborador = v_colaborador)
     or exists (select 1 from public.salida_stock where id_colaborador = v_colaborador)
     or exists (select 1 from public.detalle_factura where id_producto = v_producto)
     or exists (select 1 from public.conciliacion_cambio_observado
                where id_producto is distinct from v_producto
                  and id_colaborador is distinct from v_colaborador)
     or exists (select 1 from public.conciliacion_corte_guardia g
                where not exists (select 1 from public.conteo_inicial_conciliacion c
                                  where c.id = g.id_conteo and c.id_producto = v_producto))
     or exists (select 1 from public.conciliacion_traslado_corte)
     or exists (select 1 from public.conciliacion_factura_efecto)
     or exists (select 1 from public.conciliacion_entrega_efecto)
     or exists (select 1 from public.conciliacion_salida_efecto)
     or exists (select 1 from public.conciliacion_traspaso_efecto)
     or exists (select 1 from public.conciliacion_anulacion_efecto) then
    raise exception 'Los fixtures o la guardia tienen datos inesperados; no se limpio nada.';
  end if;
  delete from public.conciliacion_corte_guardia
  where id_conteo in (select id from public.conteo_inicial_conciliacion where id_producto = v_producto);
  delete from public.conteo_inicial_conciliacion
  where id_producto = v_producto
    and clave_inicio in ('35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid,
                         '35a64c6f-cbcb-4b1f-bbbb-8de57be11d32'::uuid);
  delete from public.transferencia_colaborador_solicitud
  where id_colaborador = v_colaborador and motivo = 'QA-CONC-CORTE-TRASLADO';
  update public.colaborador_stock_dotacion set cantidad_en_uso = 0
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'UNICA';
  delete from public.colaborador_stock_dotacion
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'UNICA';
  delete from public.inventario_stock
  where id_producto = v_producto and id_sucursal in (11, v_destino) and talla = 'UNICA';
  delete from public.colaborador where id_colaborador = v_colaborador;
  update public.producto_catalogo set activo = false where id_producto = v_producto;
  delete from public.conciliacion_cambio_observado
  where id_producto = v_producto or id_colaborador = v_colaborador;
end;
$test$;
commit;
select 'Fixtures retirados; producto ficticio inactivo' as resultado;
