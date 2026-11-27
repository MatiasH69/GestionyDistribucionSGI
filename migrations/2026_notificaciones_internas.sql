-- Aplicar solo después de validar en Testeo. La captura queda desactivada.
create table public.notificaciones_configuracion (
  id integer primary key check (id = 1),
  capturar boolean not null default false
);
insert into public.notificaciones_configuracion (id) values (1);

create table public.notificacion_interna (
  id bigint generated always as identity primary key,
  audiencia text not null check (audiencia in ('ADMIN', 'SUCURSAL')),
  id_sucursal integer references public.sucursal_usuaria(id_suc),
  tipo text not null,
  id_referencia bigint not null,
  titulo text not null,
  mensaje text not null,
  fecha timestamptz not null default clock_timestamp(),
  check ((audiencia = 'ADMIN' and id_sucursal is null)
      or (audiencia = 'SUCURSAL' and id_sucursal is not null))
);
create index notificacion_interna_admin_idx on public.notificacion_interna (id desc)
  where audiencia = 'ADMIN';
create index notificacion_interna_sucursal_idx on public.notificacion_interna (id_sucursal, id desc)
  where audiencia = 'SUCURSAL';

create table public.notificacion_interna_lectura (
  id_notificacion bigint not null references public.notificacion_interna(id),
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  fecha timestamptz not null default clock_timestamp(),
  primary key (id_notificacion, id_usuario)
);

alter table public.notificaciones_configuracion enable row level security;
alter table public.notificacion_interna enable row level security;
alter table public.notificacion_interna_lectura enable row level security;
revoke all on public.notificaciones_configuracion, public.notificacion_interna,
  public.notificacion_interna_lectura from public, anon, authenticated, service_role;
grant select on public.notificaciones_configuracion to service_role;

-- El bloqueo de la configuración sincroniza la activación con las operaciones en curso.
create function public.capturar_notificacion_interna()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_activa boolean;
  v_sucursal integer;
  v_nuevo_stock_bajo boolean;
begin
  select capturar into strict v_activa
  from public.notificaciones_configuracion where id = 1 for share;
  if not v_activa then return new; end if;

  if tg_table_name = 'inventario_stock' then
    if tg_op = 'INSERT' then
      v_nuevo_stock_bajo := new.cantidad_disponible <= new.umbral_stock_bajo;
    else
      v_nuevo_stock_bajo := new.cantidad_disponible <= new.umbral_stock_bajo
        and (old.cantidad_disponible > old.umbral_stock_bajo
          or new.id_sucursal is distinct from old.id_sucursal
          or new.id_producto is distinct from old.id_producto
          or new.talla is distinct from old.talla);
    end if;
    if v_nuevo_stock_bajo then
      insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
      values ('SUCURSAL', new.id_sucursal, 'stock_bajo', new.id_stock, 'Stock bajo',
        format('Producto #%s, talla %s: %s unidades (umbral %s).',
          new.id_producto, new.talla, new.cantidad_disponible, new.umbral_stock_bajo));
    end if;
  elsif tg_table_name = 'entrega_insumo' then
    insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
    values ('SUCURSAL', new.id_sucursal, 'entrega', new.id_entrega, 'Entrega registrada',
      format('Se registró la entrega #%s.', new.id_entrega));
  elsif tg_table_name in ('solicitud_ajuste_inventario', 'anulacion_factura_solicitud') then
    if tg_op = 'INSERT' and new.estado = 'PENDIENTE' then
      insert into public.notificacion_interna (audiencia, tipo, id_referencia, titulo, mensaje)
      values ('ADMIN', tg_table_name, new.id_solicitud, 'Solicitud pendiente',
        format('La sucursal #%s registró una solicitud #%s (%s).', new.id_sucursal, new.id_solicitud,
          case tg_table_name when 'solicitud_ajuste_inventario' then 'ajuste de inventario' else 'anulación de factura' end));
    elsif tg_op = 'UPDATE' and old.estado = 'PENDIENTE' and new.estado in ('APROBADA', 'RECHAZADA') then
      insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
      values ('SUCURSAL', new.id_sucursal, tg_table_name, new.id_solicitud, 'Solicitud resuelta',
        format('La solicitud #%s (%s) fue %s.', new.id_solicitud,
          case tg_table_name when 'solicitud_ajuste_inventario' then 'ajuste de inventario' else 'anulación de factura' end,
          lower(new.estado)));
    end if;
  elsif tg_table_name = 'correccion_factura' then
    insert into public.notificacion_interna (audiencia, tipo, id_referencia, titulo, mensaje)
    values ('ADMIN', 'correccion_factura', new.id, 'Corrección pendiente',
      format('La sucursal #%s solicitó la corrección #%s.', new.id_sucursal, new.id));
  elsif tg_table_name = 'correccion_factura_resolucion' then
    select id_sucursal into strict v_sucursal from public.correccion_factura where id = new.id_correccion;
    insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
    values ('SUCURSAL', v_sucursal, 'correccion_factura', new.id_correccion, 'Corrección resuelta',
      format('La corrección #%s fue %s.', new.id_correccion, lower(new.estado)));
  elsif tg_table_name in ('transferencia_stock_solicitud', 'transferencia_colaborador_solicitud') then
    if tg_op = 'INSERT' and new.estado = 'PENDIENTE' then
      insert into public.notificacion_interna (audiencia, tipo, id_referencia, titulo, mensaje)
      values ('ADMIN', tg_table_name, new.id_solicitud, 'Transferencia pendiente',
        format('Hay una solicitud de transferencia #%s entre las sucursales #%s y #%s.',
          new.id_solicitud, new.id_sucursal_origen, new.id_sucursal_destino));
    elsif tg_op = 'UPDATE' and old.estado = 'PENDIENTE' and new.estado in ('APROBADA', 'RECHAZADA') then
      insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
      select 'SUCURSAL', sucursal, tg_table_name, new.id_solicitud, 'Transferencia resuelta',
        format('La solicitud de transferencia #%s fue %s.', new.id_solicitud, lower(new.estado))
      from (select distinct unnest(array[new.id_sucursal_origen, new.id_sucursal_destino])::integer as sucursal) destinos;
    end if;
  elsif tg_table_name = 'transferencia_lote' then
    if tg_op = 'INSERT' and new.estado = 'EN_TRANSITO' then
      insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
      values ('SUCURSAL', new.id_sucursal_destino, 'transferencia_lote', new.id_lote, 'Transferencia en tránsito',
        format('El lote #%s está pendiente de recepción.', new.id_lote));
    elsif tg_op = 'UPDATE' and old.estado = 'EN_TRANSITO' and new.estado in ('RECIBIDO', 'RECHAZADO') then
      insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
      values ('SUCURSAL', new.id_sucursal_origen, 'transferencia_lote', new.id_lote, 'Transferencia resuelta',
        format('El lote #%s fue %s.', new.id_lote, lower(new.estado)));
    end if;
  else
    raise exception 'Origen de notificación no reconocido: %', tg_table_name;
  end if;
  return new;
end;
$function$;
revoke all on function public.capturar_notificacion_interna() from public, anon, authenticated, service_role;

create trigger notificar_stock after insert or update on public.inventario_stock
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_entrega after insert on public.entrega_insumo
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_ajuste after insert or update on public.solicitud_ajuste_inventario
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_anulacion after insert or update on public.anulacion_factura_solicitud
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_correccion after insert on public.correccion_factura
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_resolucion_correccion after insert on public.correccion_factura_resolucion
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_transferencia_stock after insert or update on public.transferencia_stock_solicitud
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_transferencia_colaborador after insert or update on public.transferencia_colaborador_solicitud
for each row execute function public.capturar_notificacion_interna();
create trigger notificar_transferencia_lote after insert or update on public.transferencia_lote
for each row execute function public.capturar_notificacion_interna();

create function public.inicializar_notificaciones_stock()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public
as $function$
begin
  if not old.capturar and new.capturar then
    insert into public.notificacion_interna (audiencia, id_sucursal, tipo, id_referencia, titulo, mensaje)
    select 'SUCURSAL', id_sucursal, 'stock_bajo', id_stock, 'Stock bajo',
      format('Producto #%s, talla %s: %s unidades (umbral %s).',
        id_producto, talla, cantidad_disponible, umbral_stock_bajo)
    from public.inventario_stock where cantidad_disponible <= umbral_stock_bajo;
  end if;
  return new;
end;
$function$;
create trigger inicializar_notificaciones_stock after update on public.notificaciones_configuracion
for each row execute function public.inicializar_notificaciones_stock();
revoke all on function public.inicializar_notificaciones_stock() from public, anon, authenticated, service_role;

create function public.activar_captura_notificaciones()
returns void language plpgsql security definer
set search_path = pg_catalog, public
as $function$
begin
  lock table public.inventario_stock in share row exclusive mode;
  update public.notificaciones_configuracion set capturar = true where id = 1 and not capturar;
  if not found then
    raise exception using errcode = 'P0001', message = 'La captura ya está activa o falta su configuración.';
  end if;
end;
$function$;
revoke all on function public.activar_captura_notificaciones() from public, anon, authenticated;
grant execute on function public.activar_captura_notificaciones() to service_role;

create function public.listar_notificaciones_internas(p_usuario uuid, p_offset integer, p_limit integer)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_sucursal integer;
  v_rol text;
  v_items jsonb;
  v_mas boolean;
begin
  if p_usuario is null or p_offset is null or p_offset < 0 or p_limit is null or p_limit not between 1 and 100 then
    raise exception using errcode = 'P0001', message = 'Parámetros de notificaciones inválidos.';
  end if;
  select id_suc, rol into v_sucursal, v_rol
  from public.sucursal_usuaria where id_usuario = p_usuario and estado;
  if not found then raise exception using errcode = '42501', message = 'Usuario inactivo o inexistente.'; end if;
  with pagina as (
    select n.id as orden, n.id::text as id, n.tipo, n.id_referencia::text as id_referencia, n.titulo, n.mensaje, n.fecha,
      (l.id_notificacion is not null) as leido
    from public.notificacion_interna n
    left join public.notificacion_interna_lectura l on l.id_notificacion = n.id and l.id_usuario = p_usuario
    where (n.audiencia = 'ADMIN' and v_rol = 'admin')
       or (n.audiencia = 'SUCURSAL' and n.id_sucursal = v_sucursal)
    order by n.id desc offset p_offset limit p_limit + 1
  ), numerada as (
    select *, row_number() over (order by orden desc) as numero from pagina
  )
  select coalesce(jsonb_agg(to_jsonb(numerada) - 'numero' - 'orden' order by orden desc)
    filter (where numero <= p_limit), '[]'::jsonb), count(*) > p_limit
  into v_items, v_mas from numerada;
  return jsonb_build_object('items', v_items, 'has_more', v_mas);
end;
$function$;
revoke all on function public.listar_notificaciones_internas(uuid, integer, integer) from public, anon, authenticated;
grant execute on function public.listar_notificaciones_internas(uuid, integer, integer) to service_role;

create function public.marcar_notificacion_interna_leida(p_usuario uuid, p_notificacion bigint)
returns jsonb language plpgsql security definer
set search_path = pg_catalog, public
as $function$
begin
  if p_usuario is null or p_notificacion is null or p_notificacion <= 0 then
    raise exception using errcode = 'P0001', message = 'Parámetros de notificaciones inválidos.';
  end if;
  if not exists (
    select 1 from public.notificacion_interna n
    join public.sucursal_usuaria u on u.id_usuario = p_usuario and u.estado
    where n.id = p_notificacion
      and ((n.audiencia = 'ADMIN' and u.rol = 'admin')
        or (n.audiencia = 'SUCURSAL' and n.id_sucursal = u.id_suc))
  ) then raise exception using errcode = 'P0002', message = 'Notificación no encontrada.'; end if;
  insert into public.notificacion_interna_lectura (id_notificacion, id_usuario)
  values (p_notificacion, p_usuario) on conflict do nothing;
  return jsonb_build_object('status', 'success');
end;
$function$;
revoke all on function public.marcar_notificacion_interna_leida(uuid, bigint) from public, anon, authenticated;
grant execute on function public.marcar_notificacion_interna_leida(uuid, bigint) to service_role;
