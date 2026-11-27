-- Aplicar únicamente en Testeo después de las migraciones de inventario existentes.
-- Los ajustes se solicitan por conteo y solo Superadmin puede resolverlos.

alter table public.inventario_stock
  add column version_conteo bigint not null default 0;

create function public.actualizar_version_conteo_stock()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $function$
begin
  if new.cantidad_disponible is distinct from old.cantidad_disponible
     or new.id_producto is distinct from old.id_producto
     or new.id_sucursal is distinct from old.id_sucursal
     or new.talla is distinct from old.talla then
    new.version_conteo := old.version_conteo + 1;
  else
    new.version_conteo := old.version_conteo;
  end if;
  return new;
end;
$function$;

create trigger actualizar_version_conteo_stock
before update on public.inventario_stock
for each row execute function public.actualizar_version_conteo_stock();

revoke all on function public.actualizar_version_conteo_stock()
  from public, anon, authenticated;

create table public.solicitud_ajuste_inventario (
  id_solicitud bigint generated always as identity primary key,
  clave_solicitud uuid not null unique,
  id_stock integer not null references public.inventario_stock(id_stock),
  id_sucursal integer not null references public.sucursal_usuaria(id_suc),
  id_usuario_solicita uuid not null references public.sucursal_usuaria(id_usuario),
  cantidad_sistema integer not null check (cantidad_sistema >= 0),
  version_conteo bigint not null,
  cantidad_contada integer not null check (cantidad_contada >= 0),
  motivo text not null check (length(btrim(motivo)) > 0),
  fecha_solicitud timestamp with time zone not null default now(),
  estado text not null default 'PENDIENTE'
    check (estado in ('PENDIENTE', 'APROBADA', 'RECHAZADA')),
  clave_resolucion uuid unique,
  id_usuario_resuelve uuid references public.sucursal_usuaria(id_usuario),
  fecha_resolucion timestamp with time zone,
  observacion_resolucion text,
  check (cantidad_sistema <> cantidad_contada),
  check (
    (estado = 'PENDIENTE' and clave_resolucion is null and id_usuario_resuelve is null
      and fecha_resolucion is null and observacion_resolucion is null)
    or
    (estado <> 'PENDIENTE' and clave_resolucion is not null and id_usuario_resuelve is not null
      and fecha_resolucion is not null and observacion_resolucion is not null)
  )
);

create unique index solicitud_ajuste_inventario_pendiente_stock
  on public.solicitud_ajuste_inventario(id_stock) where estado = 'PENDIENTE';

alter table public.solicitud_ajuste_inventario enable row level security;
revoke all on table public.solicitud_ajuste_inventario from public, anon, authenticated;
grant select, insert, update on table public.solicitud_ajuste_inventario to service_role;
grant usage, select on sequence public.solicitud_ajuste_inventario_id_solicitud_seq to service_role;

create function public.solicitar_ajuste_inventario(
  p_clave uuid,
  p_id_stock integer,
  p_id_sucursal integer,
  p_id_usuario uuid,
  p_cantidad_sistema integer,
  p_version_conteo bigint,
  p_cantidad_contada integer,
  p_motivo text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_existente public.solicitud_ajuste_inventario%rowtype;
  v_stock public.inventario_stock%rowtype;
  v_id bigint;
begin
  if p_clave is null or p_id_stock is null or p_id_stock <= 0
     or p_id_sucursal is null or p_id_sucursal <= 0 or p_id_usuario is null
     or p_cantidad_sistema is null or p_cantidad_sistema < 0
     or p_version_conteo is null or p_version_conteo < 0
     or p_cantidad_contada is null or p_cantidad_contada < 0
     or p_motivo is null or btrim(p_motivo) = '' then
    raise exception using errcode = 'P0001', message = 'Datos de ajuste inválidos.';
  end if;

  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_id_usuario and estado
      and (id_suc = p_id_sucursal or rol = 'admin')
  ) then
    raise exception using errcode = 'P0001', message = 'Sin acceso a la sucursal.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('ajuste-solicitud:' || p_clave::text, 0));
  select * into v_existente from public.solicitud_ajuste_inventario
    where clave_solicitud = p_clave;
  if found then
    if v_existente.id_stock <> p_id_stock
       or v_existente.id_sucursal <> p_id_sucursal
       or v_existente.id_usuario_solicita <> p_id_usuario
       or v_existente.cantidad_sistema <> p_cantidad_sistema
       or v_existente.version_conteo <> p_version_conteo
       or v_existente.cantidad_contada <> p_cantidad_contada
       or v_existente.motivo <> btrim(p_motivo) then
      raise exception using errcode = 'P0001', message = 'La clave de operación ya fue utilizada.';
    end if;
    return jsonb_build_object('status', 'success', 'id_solicitud', v_existente.id_solicitud);
  end if;

  select * into v_stock from public.inventario_stock
    where id_stock = p_id_stock and id_sucursal = p_id_sucursal
    for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'Registro de inventario no encontrado.';
  end if;
  if v_stock.version_conteo <> p_version_conteo
     or v_stock.cantidad_disponible <> p_cantidad_sistema then
    raise exception using errcode = 'P0001', message = 'El stock cambió. Actualiza el inventario y realiza un nuevo conteo.';
  end if;
  if v_stock.cantidad_disponible = p_cantidad_contada then
    raise exception using errcode = 'P0001', message = 'El conteo coincide con el stock actual.';
  end if;
  if exists (
    select 1 from public.solicitud_ajuste_inventario
    where id_stock = p_id_stock and estado = 'PENDIENTE'
  ) then
    raise exception using errcode = 'P0001', message = 'Ya existe una solicitud pendiente para esta prenda.';
  end if;

  insert into public.solicitud_ajuste_inventario (
    clave_solicitud, id_stock, id_sucursal, id_usuario_solicita,
    cantidad_sistema, version_conteo, cantidad_contada, motivo
  ) values (
    p_clave, p_id_stock, p_id_sucursal, p_id_usuario,
    v_stock.cantidad_disponible, v_stock.version_conteo, p_cantidad_contada, btrim(p_motivo)
  ) returning id_solicitud into v_id;
  return jsonb_build_object('status', 'success', 'id_solicitud', v_id);
end;
$function$;

create function public.resolver_ajuste_inventario(
  p_clave uuid,
  p_id_solicitud bigint,
  p_id_usuario uuid,
  p_estado text,
  p_observacion text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_solicitud public.solicitud_ajuste_inventario%rowtype;
  v_stock public.inventario_stock%rowtype;
begin
  if p_clave is null or p_id_solicitud is null or p_id_solicitud <= 0
     or p_id_usuario is null or p_estado is null
     or p_estado not in ('APROBADA', 'RECHAZADA') or p_observacion is null then
    raise exception using errcode = 'P0001', message = 'Datos de resolución inválidos.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_id_usuario and estado and rol = 'admin'
  ) then
    raise exception using errcode = 'P0001', message = 'Solo Superadmin puede resolver ajustes.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('ajuste-resolucion:' || p_clave::text, 0));
  if exists (
    select 1 from public.solicitud_ajuste_inventario
    where clave_resolucion = p_clave and id_solicitud <> p_id_solicitud
  ) then
    raise exception using errcode = 'P0001', message = 'La clave de operación ya fue utilizada.';
  end if;

  select * into v_solicitud from public.solicitud_ajuste_inventario
    where id_solicitud = p_id_solicitud for update;
  if not found then
    raise exception using errcode = 'P0002', message = 'Solicitud de ajuste no encontrada.';
  end if;
  if v_solicitud.estado <> 'PENDIENTE' then
    if v_solicitud.clave_resolucion = p_clave
       and v_solicitud.id_usuario_resuelve = p_id_usuario
       and v_solicitud.estado = p_estado
       and v_solicitud.observacion_resolucion = p_observacion then
      return jsonb_build_object('status', 'success', 'id_solicitud', p_id_solicitud);
    end if;
    raise exception using errcode = 'P0001', message = 'La solicitud ya fue resuelta.';
  end if;

  if p_estado = 'APROBADA' then
    select * into v_stock from public.inventario_stock
      where id_stock = v_solicitud.id_stock and id_sucursal = v_solicitud.id_sucursal;
    if not found then
      raise exception using errcode = 'P0002', message = 'Registro de inventario no encontrado.';
    end if;
    perform pg_advisory_xact_lock(hashtextextended(
      format('stock:%s:%s:%s', v_stock.id_sucursal, v_stock.id_producto, v_stock.talla), 0
    ));
    select * into v_stock from public.inventario_stock
      where id_stock = v_solicitud.id_stock and id_sucursal = v_solicitud.id_sucursal
      for update;
    if not found or v_stock.version_conteo <> v_solicitud.version_conteo
       or v_stock.cantidad_disponible <> v_solicitud.cantidad_sistema then
      raise exception using errcode = 'P0001',
        message = 'El stock cambió desde el conteo. Rechaza la solicitud y realiza un nuevo conteo.';
    end if;
    update public.inventario_stock
      set cantidad_disponible = v_solicitud.cantidad_contada
      where id_stock = v_solicitud.id_stock;
  end if;

  update public.solicitud_ajuste_inventario
  set estado = p_estado, clave_resolucion = p_clave, id_usuario_resuelve = p_id_usuario,
      fecha_resolucion = now(), observacion_resolucion = p_observacion
  where id_solicitud = p_id_solicitud;
  return jsonb_build_object('status', 'success', 'id_solicitud', p_id_solicitud);
end;
$function$;

revoke all on function public.solicitar_ajuste_inventario(uuid, integer, integer, uuid, integer, bigint, integer, text)
  from public, anon, authenticated;
revoke all on function public.resolver_ajuste_inventario(uuid, bigint, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.solicitar_ajuste_inventario(uuid, integer, integer, uuid, integer, bigint, integer, text)
  to service_role;
grant execute on function public.resolver_ajuste_inventario(uuid, bigint, uuid, text, text)
  to service_role;
