-- Aplicar solo después de validar en Testeo y de 2026_facturas_completas.sql.
create table public.correccion_factura (
  id bigint generated always as identity primary key,
  clave uuid not null unique,
  request_hash text not null check (request_hash ~ '^[0-9a-f]{64}$'),
  id_factura integer not null references public.factura_ingreso(id_factura),
  id_sucursal integer not null references public.sucursal_usuaria(id_suc),
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  fecha timestamptz not null default clock_timestamp(),
  motivo text not null check (length(btrim(motivo)) between 1 and 1000),
  anterior jsonb not null check (jsonb_typeof(anterior) = 'object'),
  propuesto jsonb not null check (jsonb_typeof(propuesto) = 'object')
);

create table public.correccion_factura_resolucion (
  id_correccion bigint primary key references public.correccion_factura(id),
  clave uuid not null unique,
  request_hash text not null check (request_hash ~ '^[0-9a-f]{64}$'),
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  estado text not null check (estado in ('APROBADA', 'RECHAZADA')),
  observacion text not null check (length(btrim(observacion)) between 1 and 1000),
  fecha timestamptz not null default clock_timestamp()
);

create index correccion_factura_factura_idx on public.correccion_factura (id_factura, id desc);
alter table public.correccion_factura enable row level security;
alter table public.correccion_factura_resolucion enable row level security;
revoke all on public.correccion_factura, public.correccion_factura_resolucion from public, anon, authenticated, service_role;
grant select, insert on public.correccion_factura, public.correccion_factura_resolucion to service_role;
grant usage, select on sequence public.correccion_factura_id_seq to service_role;

create function public.proteger_correccion_factura()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  raise exception using errcode = 'P0001', message = 'Las correcciones y resoluciones son inalterables.';
end;
$function$;
create trigger proteger_correccion_factura before update or delete on public.correccion_factura
for each row execute function public.proteger_correccion_factura();
create trigger proteger_resolucion_correccion_factura before update or delete on public.correccion_factura_resolucion
for each row execute function public.proteger_correccion_factura();
revoke all on function public.proteger_correccion_factura() from public, anon, authenticated;

create view public.factura_datos_vigentes as
select f.id_factura, f.id_sucursal, f.fecha_ingreso, u.nombre_suc,
  case when c.id is null then f.correlativo_factura else (c.propuesto ->> 'correlativo_factura')::integer end as correlativo_factura,
  case when c.id is null then f.rut_proveedor else c.propuesto ->> 'rut_proveedor' end as rut_proveedor,
  case when c.id is null then f.nombre_proveedor else c.propuesto ->> 'nombre_proveedor' end as nombre_proveedor,
  case when c.id is null then f.comprobante_path else c.propuesto ->> 'comprobante_path' end as comprobante_path,
  case when c.id is null then f.comprobante_tipo else c.propuesto ->> 'comprobante_tipo' end as comprobante_tipo,
  case when c.id is null then f.comprobante_sha256 else c.propuesto ->> 'comprobante_sha256' end as comprobante_sha256,
  coalesce(c.id, 0) as version_correccion
from public.factura_ingreso f
left join public.sucursal_usuaria u on u.id_suc = f.id_sucursal
left join lateral (
  select s.id, s.propuesto
  from public.correccion_factura s
  join public.correccion_factura_resolucion r on r.id_correccion = s.id and r.estado = 'APROBADA'
  where s.id_factura = f.id_factura
  order by s.id desc limit 1
) c on true;
revoke all on public.factura_datos_vigentes from public, anon, authenticated;
grant select on public.factura_datos_vigentes to service_role;

-- Las combinaciones históricas aprobadas permanecen reservadas para su factura.
create function public.proteger_folio_corregido()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  perform pg_advisory_xact_lock(hashtextextended(format('factura:%s', new.correlativo_factura), 0));
  if exists (
    select 1 from public.correccion_factura s
    join public.correccion_factura_resolucion r on r.id_correccion = s.id and r.estado = 'APROBADA'
    where (s.propuesto ->> 'correlativo_factura')::integer = new.correlativo_factura
      and ltrim(regexp_replace(upper(s.propuesto ->> 'rut_proveedor'), '[^0-9K]', '', 'g'), '0')
          = ltrim(regexp_replace(upper(new.rut_proveedor), '[^0-9K]', '', 'g'), '0')
  ) then
    raise exception using errcode = 'P0001', message = 'El proveedor ya tiene una factura con ese número.';
  end if;
  return new;
end;
$function$;
create trigger proteger_folio_corregido before insert on public.factura_ingreso
for each row execute function public.proteger_folio_corregido();
revoke all on function public.proteger_folio_corregido() from public, anon, authenticated;

create function public.usar_datos_vigentes_anulacion()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  select correlativo_factura, rut_proveedor, nombre_proveedor
    into new.folio_factura, new.rut_proveedor, new.nombre_proveedor
  from public.factura_datos_vigentes where id_factura = new.id_factura;
  if not found then raise exception using errcode = 'P0002', message = 'Factura no encontrada.'; end if;
  return new;
end;
$function$;
create trigger usar_datos_vigentes_anulacion before insert on public.anulacion_factura_solicitud
for each row execute function public.usar_datos_vigentes_anulacion();
revoke all on function public.usar_datos_vigentes_anulacion() from public, anon, authenticated;

create function public.solicitar_correccion_factura(
  p_clave uuid, p_hash text, p_usuario uuid, p_factura integer, p_version bigint,
  p_motivo text, p_cambios jsonb
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public, storage
as $function$
declare
  v_factura public.factura_ingreso%rowtype;
  v_actual public.factura_datos_vigentes%rowtype;
  v_previa public.correccion_factura%rowtype;
  v_nuevo jsonb;
  v_id bigint;
  v_rut text;
  v_nombre text;
  v_folio integer;
  v_path text;
  v_tipo text;
  v_sha text;
begin
  if p_clave is null or p_usuario is null or p_factura is null or p_factura <= 0
     or p_version is null or p_version < 0 or p_hash is null or p_hash !~ '^[0-9a-f]{64}$'
     or p_motivo is null or length(btrim(p_motivo)) not between 1 and 1000
     or jsonb_typeof(p_cambios) is distinct from 'object' or p_cambios = '{}'::jsonb
     or exists (select 1 from jsonb_object_keys(p_cambios) k
                where k not in ('correlativo_factura', 'rut_proveedor', 'nombre_proveedor',
                                'comprobante_path', 'comprobante_tipo', 'comprobante_sha256')) then
    raise exception using errcode = 'P0001', message = 'Datos de corrección inválidos.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('correccion-solicitud:' || p_clave::text, 0));
  select * into v_factura from public.factura_ingreso where id_factura = p_factura for update;
  if not found then raise exception using errcode = 'P0002', message = 'Factura no encontrada.'; end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_usuario and estado and id_suc = v_factura.id_sucursal
  ) then raise exception using errcode = '42501', message = 'Usuario sin acceso a la factura.'; end if;
  select * into v_previa from public.correccion_factura where clave = p_clave;
  if found then
    if v_previa.id_usuario <> p_usuario or v_previa.id_factura <> p_factura or v_previa.request_hash <> p_hash then
      return jsonb_build_object('status', 'conflict');
    end if;
    return jsonb_build_object('status', 'success', 'id_correccion', v_previa.id);
  end if;
  if exists (select 1 from public.anulacion_factura_solicitud where id_factura = p_factura and estado in ('PENDIENTE', 'APROBADA')) then
    raise exception using errcode = 'P0001', message = 'La factura tiene una anulación pendiente o aprobada.';
  end if;
  if exists (
    select 1 from public.correccion_factura s
    where s.id_factura = p_factura
      and not exists (select 1 from public.correccion_factura_resolucion r where r.id_correccion = s.id)
  ) then raise exception using errcode = 'P0001', message = 'Ya existe una corrección pendiente para esta factura.'; end if;
  select * into v_actual from public.factura_datos_vigentes where id_factura = p_factura;
  if v_actual.version_correccion <> p_version then
    raise exception using errcode = 'P0001', message = 'La factura cambió. Actualiza los datos antes de solicitar.';
  end if;
  v_rut := case when p_cambios ? 'rut_proveedor'
                then public.rut_factura_normalizado(p_cambios ->> 'rut_proveedor') else v_actual.rut_proveedor end;
  v_nombre := case when p_cambios ? 'nombre_proveedor' then btrim(p_cambios ->> 'nombre_proveedor')
                   else v_actual.nombre_proveedor end;
  v_folio := case when p_cambios ? 'correlativo_factura' then (p_cambios ->> 'correlativo_factura')::integer
                  else v_actual.correlativo_factura end;
  if v_rut is null or v_nombre is null
     or (p_cambios ? 'nombre_proveedor' and length(v_nombre) not between 1 and 200)
     or v_folio is null or v_folio <= 0 then
    raise exception using errcode = 'P0001', message = 'Proveedor o número de factura inválido.';
  end if;
  v_path := v_actual.comprobante_path;
  v_tipo := v_actual.comprobante_tipo;
  v_sha := v_actual.comprobante_sha256;
  if p_cambios ?| array['comprobante_path', 'comprobante_tipo', 'comprobante_sha256'] then
    v_path := p_cambios ->> 'comprobante_path';
    v_tipo := p_cambios ->> 'comprobante_tipo';
    v_sha := p_cambios ->> 'comprobante_sha256';
    if v_path is null or v_tipo is null or v_sha is null or v_sha !~ '^[0-9a-f]{64}$'
       or v_tipo not in ('application/pdf', 'image/jpeg', 'image/png')
       or v_path <> format('%s/%s/%s.%s', p_usuario, p_clave, v_sha,
         case v_tipo when 'application/pdf' then 'pdf' when 'image/jpeg' then 'jpg' else 'png' end)
       or not exists (select 1 from public.factura_comprobante_intento
                      where clave = p_clave and id_usuario = p_usuario and id_sucursal = v_factura.id_sucursal
                        and request_hash = p_hash and object_path = v_path and estado = 'RESERVADO' for update)
       or not exists (select 1 from storage.objects where bucket_id = 'facturas-comprobantes' and name = v_path) then
      raise exception using errcode = 'P0001', message = 'El comprobante propuesto no está disponible.';
    end if;
  end if;
  v_nuevo := jsonb_build_object('correlativo_factura', v_folio, 'rut_proveedor', v_rut,
    'nombre_proveedor', v_nombre, 'comprobante_path', v_path, 'comprobante_tipo', v_tipo, 'comprobante_sha256', v_sha);
  if v_nuevo = jsonb_build_object('correlativo_factura', v_actual.correlativo_factura,
       'rut_proveedor', v_actual.rut_proveedor, 'nombre_proveedor', v_actual.nombre_proveedor,
       'comprobante_path', v_actual.comprobante_path, 'comprobante_tipo', v_actual.comprobante_tipo,
       'comprobante_sha256', v_actual.comprobante_sha256) then
    raise exception using errcode = 'P0001', message = 'No hay cambios para solicitar.';
  end if;
  insert into public.correccion_factura (clave, request_hash, id_factura, id_sucursal, id_usuario, motivo, anterior, propuesto)
    values (p_clave, p_hash, p_factura, v_factura.id_sucursal, p_usuario, btrim(p_motivo),
      jsonb_build_object('correlativo_factura', v_actual.correlativo_factura, 'rut_proveedor', v_actual.rut_proveedor,
        'nombre_proveedor', v_actual.nombre_proveedor, 'comprobante_path', v_actual.comprobante_path,
        'comprobante_tipo', v_actual.comprobante_tipo, 'comprobante_sha256', v_actual.comprobante_sha256), v_nuevo)
    returning id into v_id;
  if p_cambios ? 'comprobante_path' then
    update public.factura_comprobante_intento set estado = 'CONSUMIDO', id_factura = p_factura where clave = p_clave;
  end if;
  return jsonb_build_object('status', 'success', 'id_correccion', v_id);
end;
$function$;
revoke all on function public.solicitar_correccion_factura(uuid, text, uuid, integer, bigint, text, jsonb) from public, anon, authenticated;
grant execute on function public.solicitar_correccion_factura(uuid, text, uuid, integer, bigint, text, jsonb) to service_role;

create function public.resolver_correccion_factura(
  p_clave uuid, p_hash text, p_usuario uuid, p_id bigint, p_estado text, p_observacion text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_correccion public.correccion_factura%rowtype;
  v_resolucion public.correccion_factura_resolucion%rowtype;
  v_factura integer;
  v_folio integer;
  v_rut text;
begin
  if p_clave is null or p_hash is null or p_hash !~ '^[0-9a-f]{64}$'
     or p_usuario is null or p_id is null or p_id <= 0
     or p_estado not in ('APROBADA', 'RECHAZADA') or p_estado is null
     or p_observacion is null or length(btrim(p_observacion)) not between 1 and 1000 then
    raise exception using errcode = 'P0001', message = 'Resolución inválida.';
  end if;
  if not exists (select 1 from public.sucursal_usuaria where id_usuario = p_usuario and estado and rol = 'admin') then
    raise exception using errcode = '42501', message = 'Se requiere un administrador activo.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('correccion-resolucion:' || p_clave::text, 0));
  select id_factura into v_factura from public.correccion_factura where id = p_id;
  if not found then raise exception using errcode = 'P0002', message = 'Solicitud no encontrada.'; end if;
  perform 1 from public.factura_ingreso where id_factura = v_factura for update;
  select * into v_correccion from public.correccion_factura where id = p_id;
  select * into v_resolucion from public.correccion_factura_resolucion where clave = p_clave;
  if found then
    if v_resolucion.id_correccion <> p_id or v_resolucion.id_usuario <> p_usuario or v_resolucion.request_hash <> p_hash then
      return jsonb_build_object('status', 'conflict');
    end if;
    return jsonb_build_object('status', 'success', 'estado', v_resolucion.estado);
  end if;
  if exists (select 1 from public.correccion_factura_resolucion where id_correccion = p_id) then
    raise exception using errcode = 'P0001', message = 'La solicitud ya fue resuelta.';
  end if;
  if p_estado = 'APROBADA' then
    if exists (select 1 from public.anulacion_factura_solicitud where id_factura = v_factura and estado in ('PENDIENTE', 'APROBADA')) then
      raise exception using errcode = 'P0001', message = 'La factura tiene una anulación pendiente o aprobada.';
    end if;
    v_folio := (v_correccion.propuesto ->> 'correlativo_factura')::integer;
    v_rut := ltrim(regexp_replace(upper(v_correccion.propuesto ->> 'rut_proveedor'), '[^0-9K]', '', 'g'), '0');
    perform pg_advisory_xact_lock(hashtextextended(format('factura:%s', v_folio), 0));
    if (v_folio <> (v_correccion.anterior ->> 'correlativo_factura')::integer
        or v_rut <> ltrim(regexp_replace(upper(v_correccion.anterior ->> 'rut_proveedor'), '[^0-9K]', '', 'g'), '0'))
       and (exists (
      select 1 from public.factura_ingreso f where f.id_factura <> v_factura and f.correlativo_factura = v_folio
        and ltrim(regexp_replace(upper(f.rut_proveedor), '[^0-9K]', '', 'g'), '0') = v_rut
    ) or exists (
      select 1 from public.correccion_factura s
      join public.correccion_factura_resolucion r on r.id_correccion = s.id and r.estado = 'APROBADA'
      where s.id_factura <> v_factura and (s.propuesto ->> 'correlativo_factura')::integer = v_folio
        and ltrim(regexp_replace(upper(s.propuesto ->> 'rut_proveedor'), '[^0-9K]', '', 'g'), '0') = v_rut
    )) then raise exception using errcode = 'P0001', message = 'El proveedor ya tiene una factura con ese número.'; end if;
  end if;
  insert into public.correccion_factura_resolucion (id_correccion, clave, request_hash, id_usuario, estado, observacion)
    values (p_id, p_clave, p_hash, p_usuario, p_estado, btrim(p_observacion));
  return jsonb_build_object('status', 'success', 'estado', p_estado);
end;
$function$;
revoke all on function public.resolver_correccion_factura(uuid, text, uuid, bigint, text, text) from public, anon, authenticated;
grant execute on function public.resolver_correccion_factura(uuid, text, uuid, bigint, text, text) to service_role;
