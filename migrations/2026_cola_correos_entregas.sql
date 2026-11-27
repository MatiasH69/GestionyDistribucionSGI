-- Aplicar solo en Testeo. La captura y el envío quedan deshabilitados por defecto.
create table public.configuracion_correo (
  id integer primary key check (id = 1),
  capturar_entregas boolean not null default false
);
insert into public.configuracion_correo (id) values (1);

create table public.cola_correo_entrega (
  id bigint generated always as identity primary key,
  id_entrega integer not null references public.entrega_insumo(id_entrega),
  destinatario_tipo text not null check (destinatario_tipo in ('sucursal', 'colaborador')),
  destinatario text,
  sucursal text not null,
  colaborador text not null,
  fecha_entrega timestamptz not null,
  estado text not null check (estado in ('PENDIENTE', 'ENVIANDO', 'ENVIADO', 'REVISION', 'SIN_DESTINATARIO', 'MISMO_DESTINATARIO')),
  intentos integer not null default 0 check (intentos >= 0),
  proximo_intento timestamptz not null default now(),
  token_reclamo uuid,
  inicio_envio timestamptz,
  fecha_actualizacion timestamptz not null default now(),
  unique (id_entrega, destinatario_tipo),
  check ((estado = 'ENVIANDO' and token_reclamo is not null and inicio_envio is not null)
         or (estado <> 'ENVIANDO' and token_reclamo is null and inicio_envio is null)),
  check (estado not in ('PENDIENTE', 'ENVIANDO') or destinatario is not null)
);

alter table public.configuracion_correo enable row level security;
alter table public.cola_correo_entrega enable row level security;
revoke all on public.configuracion_correo, public.cola_correo_entrega from public, anon, authenticated;
grant select, update on public.configuracion_correo to service_role;
grant select, insert, update on public.cola_correo_entrega to service_role;
grant usage, select on sequence public.cola_correo_entrega_id_seq to service_role;

create function public.encolar_correo_entrega()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_sucursal text;
  v_colaborador text;
  v_correo_sucursal text;
  v_correo_colaborador text;
begin
  if not coalesce((select capturar_entregas from public.configuracion_correo where id = 1), false) then
    return new;
  end if;
  select coalesce(nullif(btrim(s.nombre_suc), ''), 'Sucursal'),
         concat_ws(' ', c.nombre, c.apellido),
         nullif(btrim(s.correo_usuario_suc), ''),
         nullif(btrim(c.correo), '')
  into v_sucursal, v_colaborador, v_correo_sucursal, v_correo_colaborador
  from public.sucursal_usuaria s
  join public.colaborador c on c.id_colaborador = new.id_colaborador
  where s.id_suc = new.id_sucursal;
  if not found then
    raise exception 'No se pudieron preparar las notificaciones de la entrega.';
  end if;
  if v_correo_colaborador ilike 'sin\_correo\_%@cinepolis.com' escape '\' then
    v_correo_colaborador := null;
  end if;
  insert into public.cola_correo_entrega (
    id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
  ) values
    (new.id_entrega, 'sucursal', v_correo_sucursal, v_sucursal, v_colaborador, new.fecha_entrega,
     case when v_correo_sucursal is null then 'SIN_DESTINATARIO' else 'PENDIENTE' end),
    (new.id_entrega, 'colaborador',
     case when lower(v_correo_colaborador) = lower(v_correo_sucursal) then null else v_correo_colaborador end,
     v_sucursal, v_colaborador, new.fecha_entrega,
     case when v_correo_colaborador is null then 'SIN_DESTINATARIO'
          when lower(v_correo_colaborador) = lower(v_correo_sucursal) then 'MISMO_DESTINATARIO'
          else 'PENDIENTE' end);
  return new;
end;
$function$;

create trigger encolar_correo_entrega
after insert on public.entrega_insumo
for each row execute function public.encolar_correo_entrega();
revoke all on function public.encolar_correo_entrega() from public, anon, authenticated;

create function public.reclamar_correo_entrega()
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_correo public.cola_correo_entrega%rowtype;
begin
  if not coalesce((select capturar_entregas from public.configuracion_correo where id = 1), false) then
    return jsonb_build_object('estado', 'DESHABILITADO');
  end if;
  update public.cola_correo_entrega
  set estado = 'REVISION', token_reclamo = null, inicio_envio = null, fecha_actualizacion = now()
  where estado = 'ENVIANDO' and inicio_envio < now() - interval '15 minutes';
  select * into v_correo from public.cola_correo_entrega
  where estado = 'PENDIENTE' and proximo_intento <= now()
  order by id for update skip locked limit 1;
  if not found then
    return jsonb_build_object('estado', 'VACIO');
  end if;
  update public.cola_correo_entrega
  set estado = 'ENVIANDO', token_reclamo = gen_random_uuid(), inicio_envio = now(),
      fecha_actualizacion = now(), intentos = intentos + 1
  where id = v_correo.id returning * into v_correo;
  return jsonb_build_object(
    'estado', 'ENVIANDO', 'id', v_correo.id, 'token_reclamo', v_correo.token_reclamo,
    'id_entrega', v_correo.id_entrega, 'destinatario', v_correo.destinatario, 'intentos', v_correo.intentos,
    'sucursal', v_correo.sucursal, 'colaborador', v_correo.colaborador,
    'fecha_entrega', v_correo.fecha_entrega
  );
end;
$function$;

create function public.finalizar_correo_entrega(p_id bigint, p_token uuid, p_resultado text)
returns void language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  if p_id is null or p_token is null or p_resultado is null
     or p_resultado not in ('ENVIADO', 'REINTENTAR', 'REVISION') then
    raise exception using errcode = 'P0001', message = 'Resultado de correo inválido.';
  end if;
  update public.cola_correo_entrega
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

revoke all on function public.reclamar_correo_entrega() from public, anon, authenticated;
revoke all on function public.finalizar_correo_entrega(bigint, uuid, text) from public, anon, authenticated;
grant execute on function public.reclamar_correo_entrega() to service_role;
grant execute on function public.finalizar_correo_entrega(bigint, uuid, text) to service_role;
