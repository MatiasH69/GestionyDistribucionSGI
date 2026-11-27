-- Solo Testeo; requiere ambas migraciones de correo. Se revierten los datos.
-- Las secuencias de identificadores pueden avanzar.
begin;

do $test$
declare
  v_usuario uuid;
  v_admin uuid;
  v_colaborador integer;
  v_entrega integer;
  v_revision bigint;
  v_sin_destino bigint;
  v_resultado jsonb;
  v_rechazado boolean := false;
begin
  if (select capturar_entregas from public.configuracion_correo where id = 1) is distinct from false then
    raise exception 'La captura debe estar desactivada para esta prueba.';
  end if;
  select id_usuario into v_usuario from public.sucursal_usuaria
    where id_suc = 11 and rol = 'usuario' and estado and id_usuario is not null;
  select id_usuario into v_admin from public.sucursal_usuaria
    where rol = 'admin' and estado and id_usuario is not null limit 1;
  if v_usuario is null or v_admin is null then raise exception 'Faltan cuentas de prueba activas.'; end if;

  insert into public.colaborador (
    rut, nombre, apellido, correo, tipo_personal, talla_superior, talla_inferior, fecha_ingreso, id_sucursal
  ) values (
    'P-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
    'Prueba', 'Temporal', null, 'Staff Normal', 'UNICA', 'UNICA', current_date, 11
  ) returning id_colaborador into v_colaborador;
  insert into public.entrega_insumo (id_colaborador, id_sucursal, id_usuario_despacha, firma_digital_url)
    values (v_colaborador, 11, v_usuario, 'N/A') returning id_entrega into v_entrega;
  insert into public.cola_correo_entrega (
    id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
  ) values (
    v_entrega, 'sucursal', 'sucursal@example.invalid', 'Prueba', 'Temporal', now(), 'REVISION'
  ) returning id into v_revision;
  insert into public.cola_correo_entrega (
    id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
  ) values (
    v_entrega, 'colaborador', null, 'Prueba', 'Temporal', now(), 'SIN_DESTINATARIO'
  ) returning id into v_sin_destino;

  begin
    perform public.resolver_correo_entrega(v_revision, 0, v_usuario, 'REINTENTAR', null);
  exception when sqlstate '42501' then v_rechazado := true;
  end;
  if not v_rechazado then raise exception 'Un usuario normal pudo resolver la cola.'; end if;

  v_rechazado := false;
  begin
    perform public.resolver_correo_entrega(v_sin_destino, 0, v_admin, 'CORREGIR_DESTINATARIO', 'sucursal@example.invalid');
  exception when sqlstate 'P0001' then v_rechazado := true;
  end;
  if not v_rechazado then raise exception 'Se aceptó un destinatario duplicado.'; end if;
  perform public.resolver_correo_entrega(v_sin_destino, 0, v_admin, 'CORREGIR_DESTINATARIO', 'persona@example.invalid');
  if not exists (select 1 from public.cola_correo_entrega
                 where id = v_sin_destino and estado = 'PENDIENTE' and version = 1) then
    raise exception 'No se corrigió el destinatario.';
  end if;
  if public.resolver_correo_entrega(v_sin_destino, 0, v_admin, 'CORREGIR_DESTINATARIO', 'persona@example.invalid')
       ->> 'status' <> 'conflict' then
    raise exception 'Una solicitud desactualizada no fue rechazada.';
  end if;
  perform public.resolver_correo_entrega(v_revision, 0, v_admin, 'REINTENTAR', null);
  update public.cola_correo_entrega set estado = 'REVISION' where id = v_revision;
  if public.resolver_correo_entrega(v_revision, 0, v_admin, 'REINTENTAR', null) ->> 'status' <> 'conflict' then
    raise exception 'Una repetición pudo reencolar el correo tras otro intento.';
  end if;
  perform public.resolver_correo_entrega(v_revision, 2, v_admin, 'MARCAR_ENVIADO', null);
  if not exists (select 1 from public.cola_correo_entrega
                 where id = v_revision and estado = 'ENVIADO' and destinatario is null and version = 3)
     or (select count(*) from public.auditoria_resolucion_correo
         where id_correo in (v_revision, v_sin_destino)) <> 3 then
    raise exception 'Falta resolución o auditoría.';
  end if;

  insert into public.entrega_insumo (id_colaborador, id_sucursal, id_usuario_despacha, firma_digital_url)
    values (v_colaborador, 11, v_usuario, 'N/A') returning id_entrega into v_entrega;
  insert into public.cola_correo_entrega (
    id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
  ) values (v_entrega, 'colaborador', null, 'Prueba', 'Temporal', now(), 'SIN_DESTINATARIO')
    returning id into v_sin_destino;
  perform public.resolver_correo_entrega(v_sin_destino, 0, v_admin, 'DESCARTAR', null);
  if not exists (select 1 from public.cola_correo_entrega
                 where id = v_sin_destino and estado = 'DESCARTADO'
                   and destinatario is null and sucursal = '' and colaborador = '') then
    raise exception 'No se descartó la notificación.';
  end if;
end;
$test$;

rollback;
