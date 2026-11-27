-- Solo Testeo; requiere 2026_cola_correos_salidas.sql, trazabilidad y la cola de entregas.
-- Los datos se revierten; las secuencias de identificadores pueden avanzar.
begin;

do $test$
declare
  v_usuario uuid;
  v_colaborador integer;
  v_colaborador_sin_correo integer;
  v_producto integer;
  v_id_salida integer;
  v_clave uuid := gen_random_uuid();
  v_clave_sin_correo uuid := gen_random_uuid();
  v_resultado jsonb;
  v_repetido jsonb;
begin
  if (select capturar_salidas from public.configuracion_correo where id = 1) is distinct from false then
    raise exception 'La captura de salidas debe estar desactivada para iniciar la prueba.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  if v_usuario is null then raise exception 'Se requiere la cuenta de prueba de sucursal 11.'; end if;

  update public.sucursal_usuaria
  set correo_usuario_suc = 'sucursal-prueba@example.invalid'
  where id_suc = 11;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    values ('CORREO-SALIDA-PRUEBA', 'Prueba', 'Accesorio', 'UNICA', 0)
    returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
    values (11, v_producto, 'UNICA', 5);

  v_resultado := public.ejecutar_operacion_idempotente(
    gen_random_uuid(), v_usuario, 'salida', repeat('0', 64),
    jsonb_build_object('p_origen', 'inventario', 'p_id_colaborador', null,
      'p_id_usuario', v_usuario, 'p_id_producto', v_producto, 'p_talla', 'UNICA',
      'p_cantidad', 1, 'p_id_sucursal', 11, 'p_tipo_salida', 'Merma por desgaste')
  );
  select max(id_salida) into v_id_salida from public.salida_stock
  where id_producto = v_producto and tipo_salida = 'Merma por desgaste';
  if v_resultado ->> 'status' <> 'success'
     or exists (select 1 from public.cola_correo_salida where id_salida = v_id_salida) then
    raise exception 'La captura desactivada generó notificaciones o no registró la merma.';
  end if;

  insert into public.colaborador (
    rut, nombre, apellido, correo, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Prueba', 'Temporal', 'sucursal-prueba@example.invalid', 'Staff Normal',
    'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.colaborador_stock_dotacion (
    id_colaborador, id_producto, talla, cantidad_en_uso
  ) values (v_colaborador, v_producto, 'UNICA', 1);
  update public.configuracion_correo set capturar_salidas = true where id = 1;

  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'salida', repeat('0', 64),
    jsonb_build_object('p_origen', 'dotacion', 'p_id_colaborador', v_colaborador,
      'p_id_usuario', v_usuario, 'p_id_producto', v_producto, 'p_talla', 'UNICA',
      'p_cantidad', 1, 'p_id_sucursal', 11, 'p_tipo_salida', 'Devolucion conforme a Stock')
  );
  select max(id_salida) into v_id_salida from public.salida_stock
  where id_producto = v_producto and tipo_salida = 'Devolucion conforme a Stock';
  v_repetido := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'salida', repeat('0', 64),
    jsonb_build_object('p_origen', 'dotacion', 'p_id_colaborador', v_colaborador,
      'p_id_usuario', v_usuario, 'p_id_producto', v_producto, 'p_talla', 'UNICA',
      'p_cantidad', 1, 'p_id_sucursal', 11, 'p_tipo_salida', 'Devolucion conforme a Stock')
  );
  if v_resultado <> v_repetido
     or (select count(*) from public.cola_correo_salida where id_salida = v_id_salida) <> 2
     or not exists (
       select 1 from public.cola_correo_salida
       where id_salida = v_id_salida and destinatario_tipo = 'colaborador'
         and estado = 'MISMO_DESTINATARIO' and destinatario is null
     )
     or not exists (
       select 1 from public.cola_correo_salida
       where id_salida = v_id_salida and destinatario_tipo = 'sucursal' and estado = 'PENDIENTE'
     ) then
    raise exception 'La devolución no generó una notificación atómica, idempotente y sin duplicados.';
  end if;

  insert into public.colaborador (
    rut, nombre, apellido, correo, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Prueba', 'Sin Correo', null, 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador_sin_correo;
  insert into public.colaborador_stock_dotacion (
    id_colaborador, id_producto, talla, cantidad_en_uso
  ) values (v_colaborador_sin_correo, v_producto, 'UNICA', 1);

  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave_sin_correo, v_usuario, 'salida', repeat('0', 64),
    jsonb_build_object('p_origen', 'dotacion', 'p_id_colaborador', v_colaborador_sin_correo,
      'p_id_usuario', v_usuario, 'p_id_producto', v_producto, 'p_talla', 'UNICA',
      'p_cantidad', 1, 'p_id_sucursal', 11, 'p_tipo_salida', 'Devolucion conforme a Stock')
  );
  select max(id_salida) into v_id_salida from public.salida_stock
  where id_producto = v_producto and tipo_salida = 'Devolucion conforme a Stock';
  if v_resultado ->> 'status' <> 'success'
     or not exists (
       select 1 from public.cola_correo_salida
       where id_salida = v_id_salida and destinatario_tipo = 'colaborador'
         and estado = 'SIN_DESTINATARIO'
     ) then
    raise exception 'La falta de correo del colaborador no quedó registrada sin bloquear la devolución.';
  end if;
end;
$test$;

rollback;
