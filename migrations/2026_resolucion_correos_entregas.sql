-- Aplicar solo después de validar en Testeo la cola de correos de entregas.
alter table public.cola_correo_entrega
  drop constraint cola_correo_entrega_estado_check;
alter table public.cola_correo_entrega
  add constraint cola_correo_entrega_estado_check
  check (estado in ('PENDIENTE', 'ENVIANDO', 'ENVIADO', 'REVISION',
                    'SIN_DESTINATARIO', 'MISMO_DESTINATARIO', 'DESCARTADO')),
  add column version bigint not null default 0;

create function public.versionar_cola_correo_entrega()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  new.version := old.version + 1;
  return new;
end;
$function$;
create trigger versionar_cola_correo_entrega
before update on public.cola_correo_entrega
for each row execute function public.versionar_cola_correo_entrega();
revoke all on function public.versionar_cola_correo_entrega() from public, anon, authenticated;

create table public.auditoria_resolucion_correo (
  id bigint generated always as identity primary key,
  id_correo bigint not null references public.cola_correo_entrega(id),
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  accion text not null,
  estado_anterior text not null,
  version_anterior bigint not null,
  fecha timestamptz not null default now()
);
alter table public.auditoria_resolucion_correo enable row level security;
revoke all on public.auditoria_resolucion_correo from public, anon, authenticated;
grant select, insert on public.auditoria_resolucion_correo to service_role;
grant usage, select on sequence public.auditoria_resolucion_correo_id_seq to service_role;

create function public.resolver_correo_entrega(
  p_id bigint, p_version bigint, p_id_usuario uuid, p_accion text, p_destinatario text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_correo public.cola_correo_entrega%rowtype;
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

  select * into v_correo from public.cola_correo_entrega where id = p_id for update;
  if not found or v_correo.version <> p_version
     or not (
       (v_correo.estado = 'REVISION' and p_accion in ('MARCAR_ENVIADO', 'DESCARTAR', 'REINTENTAR'))
       or (v_correo.estado = 'SIN_DESTINATARIO' and p_accion in ('DESCARTAR', 'CORREGIR_DESTINATARIO'))
     ) then
    return jsonb_build_object('status', 'conflict');
  end if;
  if p_accion = 'CORREGIR_DESTINATARIO' and exists (
    select 1 from public.cola_correo_entrega
    where id_entrega = v_correo.id_entrega and id <> v_correo.id
      and destinatario is not null and lower(destinatario) = lower(v_destinatario)
      and estado <> 'DESCARTADO'
  ) then
    raise exception using errcode = 'P0001', message = 'La dirección coincide con otro destinatario de la entrega.';
  end if;
  update public.cola_correo_entrega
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
  insert into public.auditoria_resolucion_correo (id_correo, id_usuario, accion, estado_anterior, version_anterior)
    values (p_id, p_id_usuario, p_accion, v_correo.estado, v_correo.version);
  return jsonb_build_object('status', 'success');
end;
$function$;
revoke all on function public.resolver_correo_entrega(bigint, bigint, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.resolver_correo_entrega(bigint, bigint, uuid, text, text)
  to service_role;
