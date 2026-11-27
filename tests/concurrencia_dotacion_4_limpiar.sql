-- Solo Testeo, cuando ambas pestañas hayan terminado.
-- Elimina exclusivamente los fixtures identificados de esta prueba.
begin;
do $test$
declare
  v_colaborador integer;
  v_producto integer;
  v_stock integer;
  v_solicitud bigint;
begin
  select id_colaborador into strict v_colaborador from public.colaborador
  where rut = 'QA-CONC-TRAZA-2026' and nombre = 'QA Concurrencia' and apellido = 'Temporal';
  select id_producto, id_stock into strict v_producto, v_stock from public.inventario_stock
  where id_sucursal = 11 and talla = 'QA-CONC-TRAZA-2026' and cantidad_disponible = 2;
  select id_solicitud into strict v_solicitud from public.transferencia_colaborador_solicitud
  where id_colaborador = v_colaborador and motivo = 'QA-CONC-TRAZA-2026';
  if (select count(*) from public.colaborador_stock_dotacion where id_colaborador = v_colaborador) <> 1
     or not exists (select 1 from public.colaborador_stock_dotacion
                    where id_colaborador = v_colaborador and id_producto = v_producto
                      and talla = 'QA-CONC-TRAZA-2026' and cantidad_en_uso = 3)
     or (select count(*) from public.colaborador_movimiento where id_colaborador = v_colaborador) > 1
     or (select count(*) from public.transferencia_colaborador_solicitud where id_colaborador = v_colaborador) <> 1
     or exists (select 1 from public.entrega_insumo where id_colaborador = v_colaborador)
     or exists (select 1 from public.salida_stock where id_colaborador = v_colaborador) then
    raise exception 'Los fixtures cambiaron; no se realizó ninguna limpieza automática.';
  end if;

  delete from public.traslado_dotacion_detalle
  where id_movimiento in (
    select id_movimiento from public.colaborador_movimiento where id_colaborador = v_colaborador
  );
  delete from public.traslado_dotacion_registro
  where id_movimiento in (
    select id_movimiento from public.colaborador_movimiento where id_colaborador = v_colaborador
  );
  delete from public.colaborador_movimiento where id_colaborador = v_colaborador;
  delete from public.transferencia_colaborador_solicitud where id_solicitud = v_solicitud;
  update public.colaborador_stock_dotacion set cantidad_en_uso = 0
  where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'QA-CONC-TRAZA-2026';
  delete from public.colaborador_stock_dotacion where id_colaborador = v_colaborador;
  delete from public.inventario_stock where id_stock = v_stock;
  delete from public.colaborador where id_colaborador = v_colaborador;
end;
$test$;
commit;
