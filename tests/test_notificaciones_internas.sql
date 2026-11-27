-- Ejecutar solo en Testeo después de la migración, dentro de una transacción que termine en ROLLBACK.
-- Las secuencias pueden avanzar aunque los registros de prueba se reviertan.
do $test$
declare
  u uuid;
  admin uuid;
  suc integer;
  sede_admin integer;
  producto integer;
  stock integer;
  colaborador integer;
  factura integer;
  folio integer;
  aviso bigint;
  solicitud bigint;
  correccion bigint;
  lote bigint;
  clave_entrega uuid := gen_random_uuid();
  resultado jsonb;
  repetido jsonb;
  leidas jsonb;
  rechazado boolean;
begin
  select id_usuario, id_suc into u, suc from public.sucursal_usuaria
    where rol = 'usuario' and estado and id_usuario is not null order by id_suc limit 1;
  select id_usuario, id_suc into admin, sede_admin from public.sucursal_usuaria
    where rol = 'admin' and estado and id_usuario is not null limit 1;
  if u is null or admin is null then raise exception 'Se requieren cuentas activas de sucursal y Superadmin.'; end if;
  if (select capturar from public.notificaciones_configuracion where id = 1) then
    raise exception 'La captura ya estaba activa; no ejecutar esta prueba.';
  end if;
  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    values ('NOTIFICACION-PRUEBA-TEMPORAL', 'Prueba', 'Accesorio', 'UNICA', 0)
    returning id_producto into producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible, umbral_stock_bajo)
    values (suc, producto, 'UNICA', 3, 3) returning id_stock into stock;
  if exists (select 1 from public.notificacion_interna where tipo = 'stock_bajo' and id_referencia = stock) then
    raise exception 'La captura desactivada generó un aviso.';
  end if;
  perform public.activar_captura_notificaciones();
  if (select count(*) from public.notificacion_interna where tipo = 'stock_bajo' and id_referencia = stock) <> 1 then
    raise exception 'No se generó el aviso inicial de stock bajo.';
  end if;
  update public.inventario_stock set cantidad_disponible = 2 where id_stock = stock;
  if (select count(*) from public.notificacion_interna where tipo = 'stock_bajo' and id_referencia = stock) <> 1 then
    raise exception 'Se duplicó el aviso mientras el stock seguía bajo.';
  end if;
  update public.inventario_stock set cantidad_disponible = 5 where id_stock = stock;
  update public.inventario_stock set cantidad_disponible = 3 where id_stock = stock;
  update public.inventario_stock set umbral_stock_bajo = 1 where id_stock = stock;
  update public.inventario_stock set umbral_stock_bajo = 3 where id_stock = stock;
  if (select count(*) from public.notificacion_interna where tipo = 'stock_bajo' and id_referencia = stock) <> 3 then
    raise exception 'No se avisó al volver a entrar en estado bajo, incluso por cambio de umbral.';
  end if;
  select max(id) into aviso from public.notificacion_interna where tipo = 'stock_bajo' and id_referencia = stock;
  resultado := public.listar_notificaciones_internas(u, 0, 100);
  if not exists (select 1 from jsonb_array_elements(resultado -> 'items') item
                 where item ->> 'id' = aviso::text and item ->> 'leido' = 'false') then
    raise exception 'El aviso no aparece sin leer para su sucursal.';
  end if;
  resultado := public.listar_notificaciones_internas(admin, 0, 100);
  if exists (select 1 from jsonb_array_elements(resultado -> 'items') item where item ->> 'id' = aviso::text) then
    raise exception 'Otra sucursal pudo ver el aviso.';
  end if;
  rechazado := false;
  begin
    perform public.marcar_notificacion_interna_leida(admin, aviso);
  exception when sqlstate 'P0002' then rechazado := true;
  end;
  if not rechazado then raise exception 'Otra cuenta pudo marcar el aviso de la sucursal.'; end if;
  perform public.marcar_notificacion_interna_leida(u, aviso);
  perform public.marcar_notificacion_interna_leida(u, aviso);
  leidas := public.listar_notificaciones_internas(u, 0, 100);
  if not exists (select 1 from jsonb_array_elements(leidas -> 'items') item
                 where item ->> 'id' = aviso::text and item ->> 'leido' = 'true')
     or (select count(*) from public.notificacion_interna_lectura where id_notificacion = aviso and id_usuario = u) <> 1 then
    raise exception 'La lectura individual no se guardó de forma idempotente.';
  end if;
  rechazado := false;
  begin
    delete from public.notificaciones_configuracion where id = 1;
    update public.inventario_stock set cantidad_disponible = 2 where id_stock = stock;
  exception when no_data_found then rechazado := true;
  end;
  if not rechazado or (select cantidad_disponible from public.inventario_stock where id_stock = stock) <> 3 then
    raise exception 'Una falla de captura no revirtió la operación.';
  end if;

  insert into public.colaborador
    (rut, nombre, apellido, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal)
    values ('N-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
      'Prueba', 'Temporal', 'Staff Normal', 'UNICA', 'UNICA', current_date, suc)
    returning id_colaborador into colaborador;
  resultado := public.ejecutar_operacion_idempotente(clave_entrega, u, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', colaborador, 'p_id_sucursal', suc, 'p_id_usuario_despacha', u,
      'p_motivo', 'Prueba', 'p_items', jsonb_build_array(jsonb_build_object(
        'id_producto', producto, 'talla', 'UNICA', 'cantidad', 1))));
  repetido := public.ejecutar_operacion_idempotente(clave_entrega, u, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', colaborador, 'p_id_sucursal', suc, 'p_id_usuario_despacha', u,
      'p_motivo', 'Prueba', 'p_items', jsonb_build_array(jsonb_build_object(
        'id_producto', producto, 'talla', 'UNICA', 'cantidad', 1))));
  if resultado <> repetido or (select count(*) from public.notificacion_interna where tipo = 'entrega'
       and id_referencia = (resultado ->> 'id_entrega')::bigint and id_sucursal = suc) <> 1 then
    raise exception 'El aviso de entrega falta o se duplicó al repetir la operación.';
  end if;
  resultado := public.solicitar_ajuste_inventario(gen_random_uuid(), stock, suc, u, 2,
    (select version_conteo from public.inventario_stock where id_stock = stock), 1, 'Conteo ficticio');
  solicitud := (resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_ajuste_inventario(gen_random_uuid(), solicitud, admin, 'RECHAZADA', 'Prueba');
  if (select count(*) from public.notificacion_interna where tipo = 'solicitud_ajuste_inventario'
      and id_referencia = solicitud) <> 2 then raise exception 'Faltan avisos de ajuste.'; end if;

  loop
    folio := 1700000000 + floor(random() * 100000000)::integer;
    exit when not exists (select 1 from public.factura_ingreso where correlativo_factura = folio);
  end loop;
  resultado := public.registrar_factura_ingreso_atomica(folio, '12.345.678-5', 'Proveedor ficticio', suc, u,
    jsonb_build_array(jsonb_build_object('id_producto', producto, 'talla', 'UNICA', 'cantidad', 2)));
  factura := (resultado ->> 'id_factura')::integer;
  resultado := public.solicitar_correccion_factura(gen_random_uuid(), repeat('a', 64), u, factura, 0,
    'Prueba', jsonb_build_object('nombre_proveedor', 'Proveedor corregido'));
  correccion := (resultado ->> 'id_correccion')::bigint;
  perform public.resolver_correccion_factura(gen_random_uuid(), repeat('b', 64), admin, correccion, 'RECHAZADA', 'Prueba');
  if (select count(*) from public.notificacion_interna where tipo = 'correccion_factura'
      and id_referencia = correccion) <> 2 then raise exception 'Faltan avisos de corrección.'; end if;
  resultado := public.solicitar_anulacion_factura_atomica(factura, u, 'Prueba');
  solicitud := (resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_anulacion_factura_atomica(solicitud::integer, 'RECHAZADA', 'Prueba', admin);
  if (select count(*) from public.notificacion_interna where tipo = 'anulacion_factura_solicitud'
      and id_referencia = solicitud) <> 2 then raise exception 'Faltan avisos de anulación.'; end if;

  resultado := public.crear_solicitud_transferencia_stock_atomica(suc, sede_admin, producto, 'UNICA', 1, 'Prueba', u);
  solicitud := (resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_transferencia_atomica('stock', solicitud, 'RECHAZADA', 'Prueba', admin);
  if (select count(*) from public.notificacion_interna where tipo = 'transferencia_stock_solicitud'
      and id_referencia = solicitud) <> 3 then raise exception 'Faltan avisos de transferencia de stock.'; end if;
  resultado := public.crear_solicitud_transferencia_colaborador_atomica(colaborador, suc, sede_admin, 'Prueba', u);
  solicitud := (resultado ->> 'id_solicitud')::bigint;
  perform public.resolver_transferencia_atomica('colaborador', solicitud, 'RECHAZADA', 'Prueba', admin);
  if (select count(*) from public.notificacion_interna where tipo = 'transferencia_colaborador_solicitud'
      and id_referencia = solicitud) <> 3 then raise exception 'Faltan avisos de transferencia de colaborador.'; end if;
  insert into public.transferencia_lote (id_sucursal_origen, id_sucursal_destino, id_usuario_envia)
    values (sede_admin, suc, admin) returning id_lote into lote;
  update public.transferencia_lote set estado = 'RECIBIDO', id_usuario_recibe = u, fecha_resolucion = now()
    where id_lote = lote;
  if not exists (select 1 from public.notificacion_interna where tipo = 'transferencia_lote'
                 and id_referencia = lote and id_sucursal = suc)
     or not exists (select 1 from public.notificacion_interna where tipo = 'transferencia_lote'
                    and id_referencia = lote and id_sucursal = sede_admin) then
    raise exception 'Faltan avisos de lote en tránsito o recibido.';
  end if;
end;
$test$;

set local role service_role;
do $test$
declare
  u uuid;
  datos jsonb;
  id_aviso bigint;
  bloqueado boolean := false;
begin
  select id_usuario into u from public.sucursal_usuaria
    where rol = 'usuario' and estado and id_usuario is not null order by id_suc limit 1;
  datos := public.listar_notificaciones_internas(u, 0, 1);
  id_aviso := (datos -> 'items' -> 0 ->> 'id')::bigint;
  if id_aviso is null then raise exception 'service_role no pudo listar los avisos.'; end if;
  perform public.marcar_notificacion_interna_leida(u, id_aviso);
  begin
    perform 1 from public.notificacion_interna limit 1;
  exception when insufficient_privilege then bloqueado := true;
  end;
  if not bloqueado then raise exception 'service_role tiene acceso directo a la tabla de avisos.'; end if;
end;
$test$;
reset role;

set local role authenticated;
do $test$
declare
  bloqueado boolean := false;
begin
  begin
    perform public.listar_notificaciones_internas(null, 0, 1);
  exception when insufficient_privilege then bloqueado := true;
  end;
  if not bloqueado then raise exception 'authenticated puede invocar la función de lectura.'; end if;
end;
$test$;
reset role;
