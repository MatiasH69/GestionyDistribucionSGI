-- Ejecutar únicamente en Testeo después de aplicar 2026_ajustes_inventario.sql.
-- Los productos, stock y solicitudes ficticios se revierten al finalizar.
-- Las secuencias de identificadores de solicitudes pueden avanzar.
begin;

do $test$
declare
  v_sucursal integer := 11;
  v_usuario uuid;
  v_admin uuid;
  v_producto integer;
  v_stock integer;
  v_clave uuid := gen_random_uuid();
  v_clave_resolucion uuid := gen_random_uuid();
  v_solicitud bigint;
  v_segunda bigint;
  v_resultado jsonb;
  v_rechazado boolean;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
    where id_suc = v_sucursal and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
    where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then
    raise exception 'Se requieren las cuentas de prueba activas de sucursal y Superadmin.';
  end if;

  loop
    v_producto := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.producto_catalogo where id_producto = v_producto);
  end loop;
  loop
    v_stock := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.inventario_stock where id_stock = v_stock);
  end loop;

  insert into public.producto_catalogo
    (id_producto, nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    overriding system value
    values (v_producto, 'AJUSTE-PRUEBA-TEMPORAL', 'Prueba', 'Accesorio', 'UNICA', 0);
  insert into public.inventario_stock
    (id_stock, id_sucursal, id_producto, talla, cantidad_disponible)
    overriding system value
    values (v_stock, v_sucursal, v_producto, 'UNICA', 10);

  v_resultado := public.solicitar_ajuste_inventario(v_clave, v_stock, v_sucursal, v_usuario, 10, 0, 7, 'Conteo ficticio');
  v_solicitud := (v_resultado ->> 'id_solicitud')::bigint;
  if public.solicitar_ajuste_inventario(v_clave, v_stock, v_sucursal, v_usuario, 10, 0, 7, 'Conteo ficticio') <> v_resultado then
    raise exception 'La repetición de la solicitud no fue idempotente.';
  end if;
  if (select cantidad_disponible from public.inventario_stock where id_stock = v_stock) <> 10 then
    raise exception 'La solicitud modificó el stock antes de la aprobación.';
  end if;

  v_rechazado := false;
  begin
    perform public.resolver_ajuste_inventario(gen_random_uuid(), v_solicitud, v_usuario, 'APROBADA', '');
  exception when sqlstate 'P0001' then
    v_rechazado := true;
  end;
  if not v_rechazado then raise exception 'Una cuenta de sucursal pudo aprobar.'; end if;

  v_resultado := public.resolver_ajuste_inventario(v_clave_resolucion, v_solicitud, v_admin, 'APROBADA', 'Aprobación ficticia');
  if public.resolver_ajuste_inventario(v_clave_resolucion, v_solicitud, v_admin, 'APROBADA', 'Aprobación ficticia') <> v_resultado then
    raise exception 'La repetición de la resolución no fue idempotente.';
  end if;
  if (select cantidad_disponible from public.inventario_stock where id_stock = v_stock) <> 7
     or (select version_conteo from public.inventario_stock where id_stock = v_stock) <> 1 then
    raise exception 'La aprobación no actualizó correctamente el stock y su versión.';
  end if;
  if not exists (
    select 1 from public.solicitud_ajuste_inventario
    where id_solicitud = v_solicitud and estado = 'APROBADA'
      and cantidad_sistema = 10 and cantidad_contada = 7
      and id_usuario_solicita = v_usuario and id_usuario_resuelve = v_admin
      and fecha_resolucion is not null
  ) then raise exception 'Falta información de auditoría del ajuste.'; end if;

  v_resultado := public.solicitar_ajuste_inventario(gen_random_uuid(), v_stock, v_sucursal, v_usuario, 7, 1, 8, 'Segundo conteo ficticio');
  v_segunda := (v_resultado ->> 'id_solicitud')::bigint;
  update public.inventario_stock set cantidad_disponible = 6 where id_stock = v_stock;
  update public.inventario_stock set cantidad_disponible = 7 where id_stock = v_stock;
  v_rechazado := false;
  begin
    perform public.resolver_ajuste_inventario(gen_random_uuid(), v_segunda, v_admin, 'APROBADA', '');
  exception when sqlstate 'P0001' then
    v_rechazado := true;
  end;
  if not v_rechazado then raise exception 'Se aprobó un conteo desactualizado.'; end if;
  if (select cantidad_disponible from public.inventario_stock where id_stock = v_stock) <> 7 then
    raise exception 'El intento de aprobación desactualizado modificó el stock.';
  end if;
  perform public.resolver_ajuste_inventario(gen_random_uuid(), v_segunda, v_admin, 'RECHAZADA', 'Requiere nuevo conteo');
end;
$test$;

rollback;
