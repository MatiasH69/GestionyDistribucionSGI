-- Solo Testeo; requiere 2026_cola_correos_entregas.sql. Los datos se revierten.
-- Las secuencias de identificadores pueden avanzar.
begin;

do $test$
declare
  v_usuario uuid;
  v_producto integer;
  v_colaborador integer;
  v_entrega bigint;
  v_clave uuid := gen_random_uuid();
  v_resultado jsonb;
  v_repetido jsonb;
  v_reclamo jsonb;
begin
  select id_usuario into v_usuario from public.sucursal_usuaria
  where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  if v_usuario is null then raise exception 'Se requiere la cuenta de prueba de sucursal 11.'; end if;

  insert into public.producto_catalogo (nombre_item, categoria, tipo_prenda, talla, precio_unitario)
    values ('CORREO-PRUEBA-TEMPORAL', 'Prueba', 'Accesorio', 'UNICA', 0)
    returning id_producto into v_producto;
  insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible)
    values (11, v_producto, 'UNICA', 3);
  insert into public.colaborador (
    rut, nombre, apellido, correo, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Prueba', 'Temporal', null, 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  update public.configuracion_correo set capturar_entregas = false where id = 1;
  v_resultado := public.ejecutar_operacion_idempotente(
    gen_random_uuid(), v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba ficticia',
      'p_items', jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1)))
  );
  if exists (select 1 from public.cola_correo_entrega where id_entrega = (v_resultado ->> 'id_entrega')::integer)
     or public.reclamar_correo_entrega() ->> 'estado' <> 'DESHABILITADO' then
    raise exception 'La captura deshabilitada generó o reclamó correos.';
  end if;
  update public.configuracion_correo set capturar_entregas = true where id = 1;

  v_resultado := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba ficticia',
      'p_items', jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1)))
  );
  v_entrega := (v_resultado ->> 'id_entrega')::bigint;
  v_repetido := public.ejecutar_operacion_idempotente(
    v_clave, v_usuario, 'entrega', repeat('0', 64),
    jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
      'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba ficticia',
      'p_items', jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1)))
  );
  if v_resultado <> v_repetido
     or (select count(*) from public.cola_correo_entrega where id_entrega = v_entrega) <> 2
     or not exists (select 1 from public.cola_correo_entrega
                    where id_entrega = v_entrega and destinatario_tipo = 'colaborador' and estado = 'SIN_DESTINATARIO')
     or (select cantidad_disponible from public.inventario_stock
         where id_sucursal = 11 and id_producto = v_producto and talla = 'UNICA') <> 1 then
    raise exception 'La entrega o la cola no son atómicas o idempotentes.';
  end if;

  if exists (select 1 from public.cola_correo_entrega where id_entrega = v_entrega and estado = 'PENDIENTE') then
    v_reclamo := public.reclamar_correo_entrega();
    if (v_reclamo ->> 'id_entrega')::bigint <> v_entrega then
      raise exception 'La cola de Testeo contiene otros envíos pendientes; no continuar la prueba.';
    end if;
    perform public.finalizar_correo_entrega((v_reclamo ->> 'id')::bigint,
      (v_reclamo ->> 'token_reclamo')::uuid, 'REVISION');
    if not exists (select 1 from public.cola_correo_entrega
                   where id = (v_reclamo ->> 'id')::bigint and estado = 'REVISION') then
      raise exception 'El resultado incierto no quedó en revisión.';
    end if;
  end if;

  update public.colaborador
    set correo = (select correo_usuario_suc from public.sucursal_usuaria where id_suc = 11)
    where id_colaborador = v_colaborador;
  if (select correo from public.colaborador where id_colaborador = v_colaborador) is not null then
    v_resultado := public.ejecutar_operacion_idempotente(
      gen_random_uuid(), v_usuario, 'entrega', repeat('0', 64),
      jsonb_build_object('p_id_colaborador', v_colaborador, 'p_id_sucursal', 11,
        'p_id_usuario_despacha', v_usuario, 'p_motivo', 'Prueba ficticia',
        'p_items', jsonb_build_array(jsonb_build_object('id_producto', v_producto, 'talla', 'UNICA', 'cantidad', 1)))
    );
    if not exists (select 1 from public.cola_correo_entrega
                   where id_entrega = (v_resultado ->> 'id_entrega')::integer
                     and destinatario_tipo = 'colaborador' and estado = 'MISMO_DESTINATARIO') then
      raise exception 'No se evitó el destinatario duplicado.';
    end if;
  end if;
end;
$test$;

rollback;
