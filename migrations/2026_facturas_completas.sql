-- Aplicar únicamente en Testeo después de validar. Las facturas históricas conservan campos nulos.
alter table public.factura_ingreso
  add column fecha_emision date,
  add column total_impreso bigint check (total_impreso >= 0),
  add column total_prendas bigint check (total_prendas >= 0),
  add column comprobante_path text,
  add column comprobante_tipo text check (comprobante_tipo in ('application/pdf', 'image/jpeg', 'image/png')),
  add column comprobante_sha256 text check (comprobante_sha256 ~ '^[0-9a-f]{64}$'),
  add constraint factura_completa_campos_check check (
    (fecha_emision is null and total_impreso is null and total_prendas is null
      and comprobante_path is null and comprobante_tipo is null and comprobante_sha256 is null)
    or
    (fecha_emision is not null and total_impreso is not null and total_prendas is not null
      and comprobante_path is not null and comprobante_tipo is not null and comprobante_sha256 is not null)
  );
alter table public.detalle_factura
  add column precio_unitario bigint check (precio_unitario >= 0);

create unique index factura_completa_proveedor_folio
  on public.factura_ingreso (rut_proveedor, correlativo_factura)
  where fecha_emision is not null;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('facturas-comprobantes', 'facturas-comprobantes', false, 10000000,
        array['application/pdf', 'image/jpeg', 'image/png']);

create table public.factura_comprobante_intento (
  clave uuid primary key,
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  id_sucursal integer not null references public.sucursal_usuaria(id_suc),
  request_hash text not null check (request_hash ~ '^[0-9a-f]{64}$'),
  object_path text not null unique,
  estado text not null check (estado in ('RESERVADO', 'CONSUMIDO', 'DESCARTADO')),
  fecha_creacion timestamptz not null default now(),
  fecha_descarte timestamptz,
  id_factura integer references public.factura_ingreso(id_factura),
  check ((estado = 'RESERVADO' and id_factura is null and fecha_descarte is null)
         or (estado = 'CONSUMIDO' and id_factura is not null and fecha_descarte is null)
         or (estado = 'DESCARTADO' and id_factura is null and fecha_descarte is not null))
);
alter table public.factura_comprobante_intento enable row level security;
revoke all on public.factura_comprobante_intento from public, anon, authenticated;
grant select, insert, update on public.factura_comprobante_intento to service_role;

create function public.reservar_comprobante_factura(
  p_clave uuid, p_usuario uuid, p_sucursal integer, p_hash text, p_path text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_intento public.factura_comprobante_intento%rowtype;
begin
  if p_clave is null or p_usuario is null or p_sucursal is null
     or p_hash is null or p_hash !~ '^[0-9a-f]{64}$'
     or p_path is null or p_path !~ '^[0-9a-f-]+/[0-9a-f-]+/[0-9a-f]{64}\.(pdf|jpg|png)$'
     or p_path not like p_usuario::text || '/' || p_clave::text || '/%' then
    raise exception using errcode = 'P0001', message = 'Reserva de comprobante inválida.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_usuario and estado and (id_suc = p_sucursal or rol = 'admin')
  ) then raise exception using errcode = '42501', message = 'Usuario sin acceso a la sucursal.'; end if;
  insert into public.factura_comprobante_intento (clave, id_usuario, id_sucursal, request_hash, object_path, estado)
    values (p_clave, p_usuario, p_sucursal, p_hash, p_path, 'RESERVADO')
    on conflict (clave) do nothing;
  select * into v_intento from public.factura_comprobante_intento where clave = p_clave for update;
  if not found or v_intento.id_usuario <> p_usuario or v_intento.id_sucursal <> p_sucursal
     or v_intento.request_hash <> p_hash or v_intento.object_path <> p_path
     or v_intento.estado = 'DESCARTADO' then
    return jsonb_build_object('status', 'conflict');
  end if;
  return jsonb_build_object('status', 'success', 'estado', v_intento.estado);
end;
$function$;
revoke all on function public.reservar_comprobante_factura(uuid, uuid, integer, text, text)
  from public, anon, authenticated;
grant execute on function public.reservar_comprobante_factura(uuid, uuid, integer, text, text)
  to service_role;

create function public.rut_factura_normalizado(p_rut text)
returns text language plpgsql immutable
set search_path = pg_catalog, public
as $function$
declare
  v_rut text;
  v_cuerpo text;
  v_digito text;
  v_suma integer := 0;
  v_factor integer := 2;
  v_resto integer;
  v_i integer;
begin
  if p_rut is null or p_rut !~ '^([0-9]{1,8}|[0-9]{1,2}(\.[0-9]{3}){2})-[0-9kK]$' then
    raise exception using errcode = 'P0001', message = 'RUT de proveedor inválido.';
  end if;
  v_rut := upper(replace(p_rut, '.', ''));
  v_cuerpo := ltrim(split_part(v_rut, '-', 1), '0');
  v_digito := split_part(v_rut, '-', 2);
  if v_cuerpo = '' then raise exception using errcode = 'P0001', message = 'RUT de proveedor inválido.'; end if;
  for v_i in reverse length(v_cuerpo)..1 loop
    v_suma := v_suma + substring(v_cuerpo from v_i for 1)::integer * v_factor;
    v_factor := case when v_factor = 7 then 2 else v_factor + 1 end;
  end loop;
  v_resto := 11 - v_suma % 11;
  if v_digito <> (case when v_resto = 11 then '0' when v_resto = 10 then 'K' else v_resto::text end) then
    raise exception using errcode = 'P0001', message = 'Dígito verificador de RUT inválido.';
  end if;
  return v_cuerpo || '-' || v_digito;
end;
$function$;
revoke all on function public.rut_factura_normalizado(text) from public, anon, authenticated;
grant execute on function public.rut_factura_normalizado(text) to service_role;

create function public.registrar_factura_completa_idempotente(
  p_clave uuid, p_usuario uuid, p_hash text, p_datos jsonb
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public, storage
as $function$
declare
  v_existente public.api_idempotency_request%rowtype;
  v_reclamo integer;
  v_rut text;
  v_folio integer;
  v_sucursal integer;
  v_emision date;
  v_total bigint;
  v_total_prendas numeric;
  v_path text;
  v_tipo text;
  v_sha text;
  v_item record;
  v_stock_count integer;
  v_factura integer;
  v_respuesta jsonb;
begin
  if p_clave is null or p_usuario is null or p_hash is null
     or p_hash !~ '^[0-9a-f]{64}$' or jsonb_typeof(p_datos) is distinct from 'object' then
    raise exception using errcode = 'P0001', message = 'Datos de factura inválidos.';
  end if;
  insert into public.api_idempotency_request (idempotency_key, id_usuario, operacion, request_hash)
    values (p_clave, p_usuario, 'factura', p_hash) on conflict (idempotency_key) do nothing;
  get diagnostics v_reclamo = row_count;
  if v_reclamo = 0 then
    select * into v_existente from public.api_idempotency_request where idempotency_key = p_clave for update;
    if not found or v_existente.id_usuario <> p_usuario or v_existente.operacion <> 'factura'
       or v_existente.request_hash <> p_hash or v_existente.respuesta is null then
      return jsonb_build_object('_idempotency_conflict', true);
    end if;
    return v_existente.respuesta;
  end if;

  v_rut := public.rut_factura_normalizado(p_datos ->> 'rut_proveedor');
  v_folio := (p_datos ->> 'correlativo_factura')::integer;
  v_sucursal := (p_datos ->> 'id_sucursal')::integer;
  v_emision := (p_datos ->> 'fecha_emision')::date;
  v_total := (p_datos ->> 'total_impreso')::bigint;
  v_path := p_datos ->> 'comprobante_path';
  v_tipo := p_datos ->> 'comprobante_tipo';
  v_sha := p_datos ->> 'comprobante_sha256';
  if v_folio is null or v_folio <= 0 or v_sucursal is null or v_emision is null
     or v_total is null or v_total < 0 or v_total > 9007199254740991
     or nullif(btrim(p_datos ->> 'nombre_proveedor'), '') is null
     or v_path is null or v_tipo is null or v_sha is null
     or v_sha !~ '^[0-9a-f]{64}$'
     or v_tipo not in ('application/pdf', 'image/jpeg', 'image/png')
     or v_path <> format('%s/%s/%s.%s', p_usuario, p_clave, v_sha,
       case v_tipo when 'application/pdf' then 'pdf' when 'image/jpeg' then 'jpg' else 'png' end) then
    raise exception using errcode = 'P0001', message = 'Datos de factura inválidos.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_usuario and estado and (id_suc = v_sucursal or rol = 'admin')
  ) then raise exception using errcode = 'P0001', message = 'El usuario no tiene acceso a esta sucursal.'; end if;
  if not exists (
    select 1 from public.factura_comprobante_intento
    where clave = p_clave and id_usuario = p_usuario and id_sucursal = v_sucursal
      and request_hash = p_hash and object_path = v_path and estado = 'RESERVADO'
    for update
  ) then raise exception using errcode = 'P0001', message = 'Reserva de comprobante no disponible.'; end if;
  if not exists (select 1 from storage.objects where bucket_id = 'facturas-comprobantes' and name = v_path) then
    raise exception using errcode = 'P0001', message = 'El comprobante no está disponible.';
  end if;
  if jsonb_typeof(p_datos -> 'items') is distinct from 'array' then
    raise exception using errcode = 'P0001', message = 'La factura debe incluir prendas.';
  end if;
  if jsonb_array_length(p_datos -> 'items') = 0 then
    raise exception using errcode = 'P0001', message = 'La factura debe incluir prendas.';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_datos -> 'items')
      as item(id_producto integer, talla text, cantidad integer, precio_unitario bigint)
    where item.id_producto is null or item.id_producto <= 0
      or item.talla is null or btrim(item.talla) = ''
      or item.cantidad is null or item.cantidad <= 0
      or item.precio_unitario is null or item.precio_unitario < 0
      or item.precio_unitario > 9007199254740991
  ) then raise exception using errcode = 'P0001', message = 'Detalle de factura inválido.'; end if;
  select sum(item.cantidad::numeric * item.precio_unitario::numeric) into v_total_prendas
  from jsonb_to_recordset(p_datos -> 'items')
    as item(id_producto integer, talla text, cantidad integer, precio_unitario bigint);
  if v_total_prendas > 9007199254740991 then
    raise exception using errcode = 'P0001', message = 'El total de prendas excede el máximo permitido.';
  end if;

  -- Compartir el bloqueo con el flujo anterior evita carreras durante la transición.
  perform pg_advisory_xact_lock(hashtextextended(format('factura:%s', v_folio), 0));
  if exists (
    select 1 from public.factura_ingreso
    where correlativo_factura = v_folio
      and ltrim(regexp_replace(upper(rut_proveedor), '[^0-9K]', '', 'g'), '0')
          = replace(v_rut, '-', '')
  ) then
    raise exception using errcode = 'P0001', message = 'El proveedor ya tiene una factura con ese número.';
  end if;

  for v_item in
    select id_producto, talla, sum(cantidad)::numeric as cantidad
    from jsonb_to_recordset(p_datos -> 'items')
      as item(id_producto integer, talla text, cantidad integer, precio_unitario bigint)
    group by id_producto, talla order by id_producto, talla
  loop
    if v_item.cantidad > 2147483647 or not exists (
      select 1 from public.producto_catalogo
      where id_producto = v_item.id_producto and activo and talla = v_item.talla
    ) then raise exception using errcode = 'P0001', message = 'Prenda o cantidad inválida.'; end if;
    perform pg_advisory_xact_lock(hashtextextended(format('stock:%s:%s:%s',
      v_sucursal, v_item.id_producto, v_item.talla), 0));
    select count(*) into v_stock_count from public.inventario_stock
    where id_sucursal = v_sucursal and id_producto = v_item.id_producto and talla = v_item.talla;
    if v_stock_count > 1 then raise exception using errcode = 'P0001', message = 'Existe stock duplicado.'; end if;
    perform 1 from public.inventario_stock
    where id_sucursal = v_sucursal and id_producto = v_item.id_producto and talla = v_item.talla for update;
  end loop;

  insert into public.factura_ingreso (
    correlativo_factura, rut_proveedor, nombre_proveedor, id_sucursal, id_usuario_registra,
    fecha_emision, total_impreso, total_prendas, comprobante_path, comprobante_tipo, comprobante_sha256
  ) values (
    v_folio, v_rut, btrim(p_datos ->> 'nombre_proveedor'), v_sucursal, p_usuario,
    v_emision, v_total, v_total_prendas::bigint, v_path, v_tipo, v_sha
  ) returning id_factura into v_factura;
  insert into public.detalle_factura (id_factura, id_producto, talla, cantidad, precio_unitario)
  select v_factura, id_producto, talla, cantidad, precio_unitario
  from jsonb_to_recordset(p_datos -> 'items')
    as item(id_producto integer, talla text, cantidad integer, precio_unitario bigint);

  for v_item in
    select id_producto, talla, sum(cantidad)::integer as cantidad
    from jsonb_to_recordset(p_datos -> 'items')
      as item(id_producto integer, talla text, cantidad integer, precio_unitario bigint)
    group by id_producto, talla order by id_producto, talla
  loop
    update public.inventario_stock
    set cantidad_disponible = cantidad_disponible + v_item.cantidad
    where id_sucursal = v_sucursal and id_producto = v_item.id_producto and talla = v_item.talla;
    if not found then
      insert into public.inventario_stock (id_sucursal, id_producto, talla, cantidad_disponible, cantidad_merma)
      values (v_sucursal, v_item.id_producto, v_item.talla, v_item.cantidad, 0);
    end if;
  end loop;
  v_respuesta := jsonb_build_object('status', 'success', 'id_factura', v_factura);
  update public.factura_comprobante_intento set estado = 'CONSUMIDO', id_factura = v_factura where clave = p_clave;
  update public.api_idempotency_request set respuesta = v_respuesta where idempotency_key = p_clave;
  return v_respuesta;
end;
$function$;
revoke all on function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.registrar_factura_completa_idempotente(uuid, uuid, text, jsonb)
  to service_role;
