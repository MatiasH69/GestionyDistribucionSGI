-- Solo Testeo sin actividad, con los fixtures temporales y ambos conteos aprobados.
-- Los cambios compensados afectan exclusivamente al stock ficticio.
begin;
set local lock_timeout = '10s';
do $test$
declare
  v_producto integer;
  v_conteo bigint;
  v_transaccion bigint;
begin
  select p.id_producto, c.id into strict v_producto, v_conteo
  from public.producto_catalogo p
  join public.conteo_inicial_conciliacion c on c.id_producto = p.id_producto
  where p.nombre_item = 'QA-GUARDIA-CONCURRENCIA-2026' and p.activo
    and c.clave_inicio = '35a64c6f-cbcb-4b1f-bbbb-8de57be11d31'::uuid
    and c.id_sucursal = 11 and c.estado = 'APROBADO';
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'SIN_CAMBIOS'
     or (select count(*) from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA'
           and cantidad_disponible = 10) <> 1 then
    raise exception 'El conteo o el stock ficticio no estan en el estado esperado.';
  end if;
  v_transaccion := txid_current();
  update public.inventario_stock set cantidad_disponible = cantidad_disponible + 1
  where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
  update public.inventario_stock set cantidad_disponible = cantidad_disponible - 1
  where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA';
  if public.consultar_guardia_conciliacion(v_conteo) ->> 'estado' is distinct from 'CAMBIOS_NO_CLASIFICADOS'
     or (select count(*) from public.conciliacion_cambio_observado
         where transaccion = v_transaccion and id_sucursal = 11 and id_producto = v_producto
           and talla = 'UNICA' and componente = 'STOCK') <> 2 then
    raise exception 'La guardia no detecto ambos cambios ficticios.';
  end if;
end;
$test$;
commit;
select 'Cambios ficticios compensados registrados' as resultado;
