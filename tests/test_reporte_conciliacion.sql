-- Ejecutar solo en Testeo después de aplicar 2026_reporte_conciliacion.sql.
-- Los fixtures se revierten; las secuencias de identificadores pueden avanzar.
begin;

do $test$
declare
  v_producto integer;
  v_colaborador integer;
  v_fila record;
begin
  if not exists (select 1 from public.sucursal_usuaria where id_suc = 11) then
    raise exception 'Se requiere la sucursal de prueba 11.';
  end if;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    values ('CONCILIACION-PRUEBA-TEMPORAL', 'Prueba', 'Accesorio', 'UNICA', 0)
    returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
    values (11, v_producto, 'UNICA', 10);
  insert into public.colaborador (
    rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior,
    fecha_ingreso, id_sucursal, activo
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16), 'Prueba', 'Temporal', 'Staff Normal',
    'UNICA', 'UNICA', current_date, 11, false
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (id_colaborador, id_producto, talla, cantidad_en_uso)
    values (v_colaborador, v_producto, 'UNICA', 3);
  insert into public.salida_stock (id_sucursal_origen, tipo_salida, id_producto, talla, cantidad)
    values (11, 'Extravio', v_producto, 'UNICA', 2),
           (11, 'Extravio', v_producto, 'UNICA', 4);

  select * into v_fila
  from public.reporte_conciliacion_inventario(11, 0, 2147483647)
  where id_producto = v_producto and talla = 'UNICA';
  if not found or v_fila.stock_disponible <> 10 or v_fila.registros_stock <> 1
     or v_fila.dotacion_en_uso <> 3
     or (v_fila.movimientos ->> 'Salidas: Extravio')::bigint is distinct from 6 then
    raise exception 'El reporte no agrupó correctamente stock, dotación y movimientos.';
  end if;

  if exists (
    select 1 from public.reporte_conciliacion_inventario(2147483647, 0, 100)
    where id_producto = v_producto
  ) then
    raise exception 'El reporte devolvió datos de otra sucursal.';
  end if;
end;
$test$;

rollback;
