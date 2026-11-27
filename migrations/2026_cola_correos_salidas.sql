-- Capture merma and return notifications in the same transaction as the movement.
-- Requires the traceable stock and delivery queue migrations.
-- Apply only to the isolated test project first; capture remains disabled by default.

alter table public.configuracion_correo
  add column if not exists capturar_salidas boolean not null default false;

create table public.cola_correo_salida (
  id bigint generated always as identity primary key,
  id_salida integer not null references public.salida_stock(id_salida),
  destinatario_tipo text not null check (destinatario_tipo in ('sucursal', 'colaborador')),
  destinatario text,
  sucursal text not null,
  colaborador text,
  fecha_salida timestamptz not null,
  movimiento text not null check (length(btrim(movimiento)) > 0),
  motivo text not null check (length(btrim(motivo)) > 0),
  prenda text not null check (length(btrim(prenda)) > 0),
  talla text not null check (length(btrim(talla)) > 0),
  cantidad integer not null check (cantidad > 0),
  estado text not null check (estado in (
    'PENDIENTE', 'ENVIANDO', 'ENVIADO', 'REVISION', 'SIN_DESTINATARIO',
    'MISMO_DESTINATARIO', 'DESCARTADO'
  )),
  intentos integer not null default 0 check (intentos >= 0),
  proximo_intento timestamptz not null default now(),
  token_reclamo uuid,
  inicio_envio timestamptz,
  fecha_actualizacion timestamptz not null default now(),
  version bigint not null default 0,
  unique (id_salida, destinatario_tipo),
  check ((estado = 'ENVIANDO' and token_reclamo is not null and inicio_envio is not null)
         or (estado <> 'ENVIANDO' and token_reclamo is null and inicio_envio is null)),
  check (estado not in ('PENDIENTE', 'ENVIANDO') or destinatario is not null)
);

alter table public.cola_correo_salida enable row level security;
revoke all on public.cola_correo_salida from public, anon, authenticated;
grant select, insert, update on public.cola_correo_salida to service_role;
grant usage, select on sequence public.cola_correo_salida_id_seq to service_role;

create function public.encolar_correo_salida()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_sucursal text;
  v_colaborador text;
  v_correo_sucursal text;
  v_correo_colaborador text;
  v_prenda text;
  v_motivo text;
begin
  if new.tipo_salida not in (
    'Merma por desgaste', 'Extravio', 'Renuncia sin devolucion',
    'Devolucion a proveedor', 'Devolucion conforme a Stock'
  ) then
    return new;
  end if;
  if not coalesce((
    select capturar_salidas from public.configuracion_correo where id = 1
  ), false) then
    return new;
  end if;

  select coalesce(nullif(btrim(s.nombre_suc), ''), 'Sucursal'),
         nullif(btrim(concat_ws(' ', c.nombre, c.apellido)), ''),
         nullif(btrim(s.correo_usuario_suc), ''),
         nullif(btrim(c.correo), ''),
         coalesce(nullif(btrim(p.nombre_item), ''), 'Prenda')
  into v_sucursal, v_colaborador, v_correo_sucursal, v_correo_colaborador, v_prenda
  from public.sucursal_usuaria s
  join public.producto_catalogo p on p.id_producto = new.id_producto
  left join public.colaborador c on c.id_colaborador = new.id_colaborador
  where s.id_suc = new.id_sucursal_origen;
  if not found then
    raise exception 'No se pudieron preparar las notificaciones del movimiento.';
  end if;
  if v_correo_colaborador ilike 'sin\_correo\_%@cinepolis.com' escape '\' then
    v_correo_colaborador := null;
  end if;
  v_motivo := coalesce(nullif(btrim(new.motivo), ''), new.tipo_salida);

  insert into public.cola_correo_salida (
    id_salida, destinatario_tipo, destinatario, sucursal, colaborador, fecha_salida,
    movimiento, motivo, prenda, talla, cantidad, estado
  ) values (
    new.id_salida, 'sucursal', v_correo_sucursal, v_sucursal, v_colaborador, new.fecha_salida,
    new.tipo_salida, v_motivo, v_prenda, new.talla, new.cantidad,
    case when v_correo_sucursal is null then 'SIN_DESTINATARIO' else 'PENDIENTE' end
  );

  if new.id_colaborador is not null then
    insert into public.cola_correo_salida (
      id_salida, destinatario_tipo, destinatario, sucursal, colaborador, fecha_salida,
      movimiento, motivo, prenda, talla, cantidad, estado
    ) values (
      new.id_salida, 'colaborador',
      case when lower(v_correo_colaborador) = lower(v_correo_sucursal) then null
           else v_correo_colaborador end,
      v_sucursal, v_colaborador, new.fecha_salida, new.tipo_salida, v_motivo, v_prenda,
      new.talla, new.cantidad,
      case when v_correo_colaborador is null then 'SIN_DESTINATARIO'
           when lower(v_correo_colaborador) = lower(v_correo_sucursal) then 'MISMO_DESTINATARIO'
           else 'PENDIENTE' end
    );
  end if;
  return new;
end;
$function$;

create trigger encolar_correo_salida
after insert on public.salida_stock
for each row execute function public.encolar_correo_salida();
revoke all on function public.encolar_correo_salida() from public, anon, authenticated;

create function public.reclamar_correo_salida()
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_correo public.cola_correo_salida%rowtype;
begin
  if not coalesce((
    select capturar_salidas from public.configuracion_correo where id = 1
  ), false) then
    return jsonb_build_object('estado', 'DESHABILITADO');
  end if;
  update public.cola_correo_salida
  set estado = 'REVISION', token_reclamo = null, inicio_envio = null,
      fecha_actualizacion = now()
  where estado = 'ENVIANDO' and inicio_envio < now() - interval '15 minutes';
  select * into v_correo from public.cola_correo_salida
  where estado = 'PENDIENTE' and proximo_intento <= now()
  order by id for update skip locked limit 1;
  if not found then
    return jsonb_build_object('estado', 'VACIO');
  end if;
  update public.cola_correo_salida
  set estado = 'ENVIANDO', token_reclamo = gen_random_uuid(), inicio_envio = now(),
      fecha_actualizacion = now(), intentos = intentos + 1
  where id = v_correo.id returning * into v_correo;
  return jsonb_build_object(
    'estado', 'ENVIANDO', 'id', v_correo.id, 'token_reclamo', v_correo.token_reclamo,
    'id_salida', v_correo.id_salida, 'destinatario', v_correo.destinatario,
    'intentos', v_correo.intentos, 'sucursal', v_correo.sucursal,
    'colaborador', v_correo.colaborador, 'fecha_salida', v_correo.fecha_salida,
    'movimiento', v_correo.movimiento, 'motivo', v_correo.motivo,
    'prenda', v_correo.prenda, 'talla', v_correo.talla, 'cantidad', v_correo.cantidad
  );
end;
$function$;

create function public.finalizar_correo_salida(p_id bigint, p_token uuid, p_resultado text)
returns void language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  if p_id is null or p_token is null or p_resultado is null
     or p_resultado not in ('ENVIADO', 'REINTENTAR', 'REVISION') then
    raise exception using errcode = 'P0001', message = 'Resultado de correo inválido.';
  end if;
  update public.cola_correo_salida
  set estado = case
        when p_resultado = 'REINTENTAR' and intentos >= 5 then 'REVISION'
        when p_resultado = 'REINTENTAR' then 'PENDIENTE'
        else p_resultado end,
      proximo_intento = case when p_resultado = 'REINTENTAR' then now() + interval '5 minutes'
                             else proximo_intento end,
      destinatario = case when p_resultado = 'ENVIADO' then null else destinatario end,
      sucursal = case when p_resultado = 'ENVIADO' then '' else sucursal end,
      colaborador = case when p_resultado = 'ENVIADO' then '' else colaborador end,
      token_reclamo = null, inicio_envio = null, fecha_actualizacion = now()
  where id = p_id and estado = 'ENVIANDO' and token_reclamo = p_token;
  if not found then
    raise exception using errcode = 'P0001', message = 'El reclamo del correo ya no está vigente.';
  end if;
end;
$function$;

create function public.versionar_cola_correo_salida()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  new.version := old.version + 1;
  return new;
end;
$function$;
create trigger versionar_cola_correo_salida
before update on public.cola_correo_salida
for each row execute function public.versionar_cola_correo_salida();

create table public.auditoria_resolucion_correo_salida (
  id bigint generated always as identity primary key,
  id_correo bigint not null references public.cola_correo_salida(id),
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  accion text not null,
  estado_anterior text not null,
  version_anterior bigint not null,
  fecha timestamptz not null default now()
);
alter table public.auditoria_resolucion_correo_salida enable row level security;
revoke all on public.auditoria_resolucion_correo_salida from public, anon, authenticated;
grant select, insert on public.auditoria_resolucion_correo_salida to service_role;
grant usage, select on sequence public.auditoria_resolucion_correo_salida_id_seq to service_role;

create function public.resolver_correo_salida(
  p_id bigint, p_version bigint, p_id_usuario uuid, p_accion text, p_destinatario text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_correo public.cola_correo_salida%rowtype;
  v_destinatario text;
begin
  if p_id is null or p_id <= 0 or p_version is null or p_version < 0
     or p_id_usuario is null or p_accion is null
     or p_accion not in ('MARCAR_ENVIADO', 'DESCARTAR', 'REINTENTAR', 'CORREGIR_DESTINATARIO') then
    raise exception using errcode = 'P0001', message = 'Resolución de correo inválida.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_id_usuario and rol = 'admin' and estado
  ) then
    raise exception using errcode = '42501', message = 'Se requiere un administrador activo.';
  end if;
  if p_accion = 'CORREGIR_DESTINATARIO' then
    v_destinatario := nullif(btrim(p_destinatario), '');
    if v_destinatario is null or length(v_destinatario) > 254
       or v_destinatario !~ '^[^[:space:]@]+@[^[:space:]@]+$'
       or v_destinatario ilike 'sin\_correo\_%@cinepolis.com' escape '\' then
      raise exception using errcode = 'P0001', message = 'Destinatario inválido.';
    end if;
  elsif p_destinatario is not null then
    raise exception using errcode = 'P0001', message = 'No corresponde modificar el destinatario.';
  end if;

  select * into v_correo from public.cola_correo_salida where id = p_id for update;
  if not found or v_correo.version <> p_version
     or not (
       (v_correo.estado = 'REVISION' and p_accion in ('MARCAR_ENVIADO', 'DESCARTAR', 'REINTENTAR'))
       or (v_correo.estado = 'SIN_DESTINATARIO' and p_accion in ('DESCARTAR', 'CORREGIR_DESTINATARIO'))
     ) then
    return jsonb_build_object('status', 'conflict');
  end if;
  if p_accion = 'CORREGIR_DESTINATARIO' and exists (
    select 1 from public.cola_correo_salida
    where id_salida = v_correo.id_salida and id <> v_correo.id
      and destinatario is not null and lower(destinatario) = lower(v_destinatario)
      and estado <> 'DESCARTADO'
  ) then
    raise exception using errcode = 'P0001', message = 'La dirección coincide con otro destinatario del movimiento.';
  end if;

  update public.cola_correo_salida
  set estado = case
        when p_accion = 'MARCAR_ENVIADO' then 'ENVIADO'
        when p_accion = 'DESCARTAR' then 'DESCARTADO'
        else 'PENDIENTE' end,
      destinatario = case
        when p_accion in ('MARCAR_ENVIADO', 'DESCARTAR') then null
        when p_accion = 'CORREGIR_DESTINATARIO' then v_destinatario
        else destinatario end,
      sucursal = case when p_accion in ('MARCAR_ENVIADO', 'DESCARTAR') then '' else sucursal end,
      colaborador = case when p_accion in ('MARCAR_ENVIADO', 'DESCARTAR') then '' else colaborador end,
      intentos = case when p_accion in ('REINTENTAR', 'CORREGIR_DESTINATARIO') then 0 else intentos end,
      proximo_intento = now(), fecha_actualizacion = now()
  where id = p_id;
  insert into public.auditoria_resolucion_correo_salida (
    id_correo, id_usuario, accion, estado_anterior, version_anterior
  ) values (p_id, p_id_usuario, p_accion, v_correo.estado, v_correo.version);
  return jsonb_build_object('status', 'success');
end;
$function$;

revoke all on function public.reclamar_correo_salida() from public, anon, authenticated;
revoke all on function public.finalizar_correo_salida(bigint, uuid, text) from public, anon, authenticated;
revoke all on function public.versionar_cola_correo_salida() from public, anon, authenticated;
revoke all on function public.resolver_correo_salida(bigint, bigint, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.reclamar_correo_salida() to service_role;
grant execute on function public.finalizar_correo_salida(bigint, uuid, text) to service_role;
grant execute on function public.resolver_correo_salida(bigint, bigint, uuid, text, text)
  to service_role;
