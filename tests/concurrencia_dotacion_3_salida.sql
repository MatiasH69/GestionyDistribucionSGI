-- Solo Testeo. Ejecutar mientras concurrencia_dotacion_2_traslado.sql espera.
begin;
do $test$
declare
  v_colaborador integer;
  v_producto integer;
  v_usuario uuid;
  v_inicio timestamptz;
  v_rechazada boolean := false;
begin
  select c.id_colaborador, d.id_producto, s.id_usuario
  into strict v_colaborador, v_producto, v_usuario
  from public.colaborador c
  join public.colaborador_stock_dotacion d on d.id_colaborador = c.id_colaborador
  join public.sucursal_usuaria s on s.id_suc = 11
  where c.rut = 'QA-CONC-TRAZA-2026' and c.id_sucursal = 11
    and d.talla = 'QA-CONC-TRAZA-2026' and s.rol = 'usuario' and s.estado;

  v_inicio := clock_timestamp();
  begin
    perform public.registrar_salida_stock_trazable_atomico(
      'dotacion', v_colaborador, v_usuario, v_producto,
      'QA-CONC-TRAZA-2026', 1, 11, 'Devolucion conforme a Stock'
    );
  exception when sqlstate 'P0001' then
    if sqlerrm <> 'La sucursal del colaborador cambió durante la operación. Vuelve a intentarlo.' then
      raise;
    end if;
    v_rechazada := true;
  end;
  if not v_rechazada or clock_timestamp() - v_inicio < interval '1 second' then
    raise exception 'No se verificó la espera y el rechazo esperado; repetir la prueba coordinada.';
  end if;
  if (select cantidad_disponible from public.inventario_stock
      where id_sucursal = 11 and id_producto = v_producto and talla = 'QA-CONC-TRAZA-2026') <> 2
     or (select cantidad_en_uso from public.colaborador_stock_dotacion
         where id_colaborador = v_colaborador and id_producto = v_producto and talla = 'QA-CONC-TRAZA-2026') <> 3
     or exists (select 1 from public.salida_stock where id_colaborador = v_colaborador)
     or not exists (
       select 1 from public.colaborador_movimiento m
       join public.traslado_dotacion_detalle d on d.id_movimiento = m.id_movimiento
       where m.id_colaborador = v_colaborador and d.id_producto = v_producto
         and d.talla = 'QA-CONC-TRAZA-2026' and d.cantidad = 3
     ) then
    raise exception 'La salida alteró el stock, la dotación o la instantánea del traslado.';
  end if;
end;
$test$;
rollback;
select 'Salida concurrente rechazada correctamente' as resultado;
