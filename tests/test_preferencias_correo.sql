-- Solo Testeo; requiere 2026_preferencias_correo.sql y las colas de correo.
-- Ejecutar con el procesador deshabilitado. La captura y todos los datos se revierten.
begin;

do $test$
declare
  v_usuario uuid;
  v_producto integer;
  v_colaborador integer;
  v_entrega_predeterminada integer;
  v_entrega_sucursal_desactivada integer;
  v_entrega_destinatarios_desactivados integer;
  v_id_salida integer;
  v_resultado jsonb;
  v_clave uuid;
  v_denegado boolean := false;
begin
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false
     or (select capturar_salidas from public.configuracion_correo where id = 1) is distinct from false then
    raise exception 'Ambas capturas deben estar desactivadas antes de iniciar la prueba.';
  end if;

  select id_usuario into v_usuario
  from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  if v_usuario is null then raise exception 'Se requiere la cuenta de prueba de sucursal 11.'; end if;

  delete from public.preferencia_correo where id_sucursal = 11;
  update public.sucursal_usuaria
  set correo_usuario_suc = 'preferencias-prueba@cinepolis.com'
  where id_suc = 11;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    values ('PREFERENCIA-CORREO-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
    returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
    values (11, v_producto, 'UNICA', 5);
  insert into public.colaborador (
    rut, nombre, apellido, correo, tipo_personal, talla_superior, talla_inferior,
    fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Preferencia', 'Prueba', 'colaborador-preferencia@cinepolis.com',
    'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  update public.configuracion_correo set capturar_entregas = true where id = 1;

  v_clave := gen_random_uuid();
  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba de preferencias',
      'p_items', jsonb_build_array(jsonb_build_object(
        'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1
      )))
  );
  v_entrega_predeterminada := (v_resultado ->> 'id_entrega')::integer;
  if (select count(*) from public.cola_correo_entrega where id_entrega = v_entrega_predeterminada) <> 2
     or not public.correo_preferencia_habilitada(11, null, 'entrega')
     or not public.correo_preferencia_habilitada(11, v_colaborador, 'entrega') then
    raise exception 'La ausencia de preferencias no dejó habilitados ambos destinatarios.';
  end if;

  perform public.actualizar_preferencias_correo(11, null, false, true, v_usuario);
  v_clave := gen_random_uuid();
  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba de preferencias',
      'p_items', jsonb_build_array(jsonb_build_object(
        'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1
      )))
  );
  v_entrega_sucursal_desactivada := (v_resultado ->> 'id_entrega')::integer;
  if (select count(*) from public.cola_correo_entrega
      where id_entrega = v_entrega_sucursal_desactivada) <> 1
     or not exists (select 1 from public.cola_correo_entrega
                    where id_entrega = v_entrega_sucursal_desactivada
                      and destinatario_tipo = 'colaborador')
     or exists (select 1 from public.cola_correo_entrega
                where id_entrega = v_entrega_sucursal_desactivada
                  and destinatario_tipo = 'sucursal')
     or (select count(*) from public.cola_correo_entrega
         where id_entrega = v_entrega_predeterminada) <> 2 then
    raise exception 'La preferencia de sucursal no respetó su alcance o modificó correos ya encolados.';
  end if;

  perform public.actualizar_preferencias_correo(11, v_colaborador, false, true, v_usuario);
  v_clave := gen_random_uuid();
  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba de preferencias',
      'p_items', jsonb_build_array(jsonb_build_object(
        'id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1
      )))
  );
  v_entrega_destinatarios_desactivados := (v_resultado ->> 'id_entrega')::integer;
  if exists (select 1 from public.cola_correo_entrega
             where id_entrega = v_entrega_destinatarios_desactivados) then
    raise exception 'Se encoló un correo para destinatarios que desactivaron el tipo.';
  end if;

  begin
    perform public.actualizar_preferencias_correo(12, null, false, false, v_usuario);
  exception when insufficient_privilege then
    v_denegado := true;
  end;
  if not v_denegado then
    raise exception 'La cuenta de sucursal pudo modificar preferencias de otra sucursal.';
  end if;

  update public.configuracion_correo set capturar_salidas = true where id = 1;
  perform public.actualizar_preferencias_correo(11, null, false, false, v_usuario);
  v_resultado := public.ejecutar_operacion_idempotente(
    gen_random_uuid(), v_usuario, 'salida', repeat('0', 64),
    jsonb_build_object('p_origen', 'inventario', 'p_id_colaborador', null,
      'p_id_usuario', v_usuario, 'p_id_producto', v_producto, 'p_talla', 'UNICA',
      'p_cantidad', 1, 'p_id_sucursal', 11, 'p_tipo_salida', 'Merma por desgaste')
  );
  select max(id_salida) into v_id_salida
  from public.salida_stock
  where id_producto = v_producto and tipo_salida = 'Merma por desgaste';
  if v_resultado ->> 'status' <> 'success'
     or exists (select 1 from public.cola_correo_salida where id_salida = v_id_salida) then
    raise exception 'La preferencia de salida no impidió encolar el correo o alteró la operación.';
  end if;
end;
$test$;

rollback;
