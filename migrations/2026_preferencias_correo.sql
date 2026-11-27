-- Preferencias por tipo y destinatario. La ausencia de una fila equivale a habilitado.
-- Los cambios solo afectan notificaciones que se capturen después de guardarlos.

create table public.preferencia_correo (
  id bigint generated always as identity primary key,
  id_sucursal integer not null references public.sucursal_usuaria(id_suc) on delete cascade,
  destinatario_tipo text not null check (destinatario_tipo in ('sucursal', 'colaborador')),
  id_colaborador integer references public.colaborador(id_colaborador) on delete cascade,
  tipo_notificacion text not null check (tipo_notificacion in ('entrega', 'salida')),
  habilitada boolean not null default true,
  actualizada_por uuid not null references public.sucursal_usuaria(id_usuario),
  fecha_actualizacion timestamptz not null default now(),
  check (
    (destinatario_tipo = 'sucursal' and id_colaborador is null)
    or (destinatario_tipo = 'colaborador' and id_colaborador is not null)
  )
);

create unique index preferencia_correo_sucursal_tipo_uq
  on public.preferencia_correo (id_sucursal, tipo_notificacion)
  where destinatario_tipo = 'sucursal';
create unique index preferencia_correo_colaborador_tipo_uq
  on public.preferencia_correo (id_colaborador, tipo_notificacion)
  where destinatario_tipo = 'colaborador';
create index preferencia_correo_sucursal_idx
  on public.preferencia_correo (id_sucursal);

alter table public.preferencia_correo enable row level security;
revoke all on public.preferencia_correo from public, anon, authenticated;
grant select, insert, update on public.preferencia_correo to service_role;
grant usage, select on sequence public.preferencia_correo_id_seq to service_role;

create function public.sincronizar_sucursal_preferencia_correo_colaborador()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  if old.id_sucursal is distinct from new.id_sucursal then
    update public.preferencia_correo
    set id_sucursal = new.id_sucursal
    where destinatario_tipo = 'colaborador'
      and id_colaborador = new.id_colaborador
      and id_sucursal = old.id_sucursal;
  end if;
  return new;
end;
$function$;
create trigger sincronizar_sucursal_preferencia_correo_colaborador
after update of id_sucursal on public.colaborador
for each row execute function public.sincronizar_sucursal_preferencia_correo_colaborador();
revoke all on function public.sincronizar_sucursal_preferencia_correo_colaborador() from public, anon, authenticated;

create function public.actualizar_preferencias_correo(
  p_id_sucursal integer,
  p_id_colaborador integer,
  p_entregas boolean,
  p_salidas boolean,
  p_id_usuario uuid
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_id_sucursal_usuario integer;
  v_rol_usuario text;
  v_tipo_destinatario text;
  v_tipo_notificacion text;
  v_habilitada boolean;
begin
  if p_id_sucursal is null or p_id_sucursal <= 0
     or p_entregas is null or p_salidas is null or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Las preferencias indicadas no son válidas.';
  end if;

  select s.id_suc, s.rol
  into v_id_sucursal_usuario, v_rol_usuario
  from public.sucursal_usuaria s
  where s.id_usuario = p_id_usuario and s.estado = true;
  if not found then
    raise exception using errcode = '42501', message = 'La cuenta no está autorizada para modificar preferencias.';
  end if;
  if v_rol_usuario <> 'admin' and v_id_sucursal_usuario <> p_id_sucursal then
    raise exception using errcode = '42501', message = 'La cuenta no está autorizada para modificar preferencias de esta sucursal.';
  end if;

  if p_id_colaborador is null then
    v_tipo_destinatario := 'sucursal';
  else
    if p_id_colaborador <= 0 or not exists (
      select 1
      from public.colaborador c
      where c.id_colaborador = p_id_colaborador
        and c.id_sucursal = p_id_sucursal
        and c.activo = true
    ) then
      raise exception using errcode = 'P0001', message = 'El colaborador no pertenece a esta sucursal o no está activo.';
    end if;
    v_tipo_destinatario := 'colaborador';
  end if;

  foreach v_tipo_notificacion in array array['entrega', 'salida'] loop
    v_habilitada := case
      when v_tipo_notificacion = 'entrega' then p_entregas
      else p_salidas
    end;

    if v_tipo_destinatario = 'sucursal' then
      insert into public.preferencia_correo (
        id_sucursal, destinatario_tipo, id_colaborador, tipo_notificacion,
        habilitada, actualizada_por, fecha_actualizacion
      ) values (
        p_id_sucursal, 'sucursal', null, v_tipo_notificacion,
        v_habilitada, p_id_usuario, now()
      )
      on conflict (id_sucursal, tipo_notificacion)
        where destinatario_tipo = 'sucursal'
      do update set
        habilitada = excluded.habilitada,
        actualizada_por = excluded.actualizada_por,
        fecha_actualizacion = excluded.fecha_actualizacion;
    else
      insert into public.preferencia_correo (
        id_sucursal, destinatario_tipo, id_colaborador, tipo_notificacion,
        habilitada, actualizada_por, fecha_actualizacion
      ) values (
        p_id_sucursal, 'colaborador', p_id_colaborador, v_tipo_notificacion,
        v_habilitada, p_id_usuario, now()
      )
      on conflict (id_colaborador, tipo_notificacion)
        where destinatario_tipo = 'colaborador'
      do update set
        id_sucursal = excluded.id_sucursal,
        habilitada = excluded.habilitada,
        actualizada_por = excluded.actualizada_por,
        fecha_actualizacion = excluded.fecha_actualizacion;
    end if;
  end loop;

  return jsonb_build_object('status', 'success');
end;
$function$;

revoke all on function public.actualizar_preferencias_correo(integer, integer, boolean, boolean, uuid)
  from public, anon, authenticated;
grant execute on function public.actualizar_preferencias_correo(integer, integer, boolean, boolean, uuid)
  to service_role;

create function public.correo_preferencia_habilitada(
  p_id_sucursal integer,
  p_id_colaborador integer,
  p_tipo_notificacion text
)
returns boolean language sql stable security invoker
set search_path = pg_catalog, public
as $function$
  select coalesce((
    select p.habilitada
    from public.preferencia_correo p
    where p.id_sucursal = p_id_sucursal
      and p.id_colaborador is not distinct from p_id_colaborador
      and p.tipo_notificacion = p_tipo_notificacion
  ), true);
$function$;

revoke all on function public.correo_preferencia_habilitada(integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.correo_preferencia_habilitada(integer, integer, text)
  to service_role;

create or replace function public.encolar_correo_entrega()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_sucursal text;
  v_colaborador text;
  v_correo_sucursal text;
  v_correo_colaborador text;
  v_habilitar_sucursal boolean;
  v_habilitar_colaborador boolean;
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

  v_habilitar_sucursal := public.correo_preferencia_habilitada(new.id_sucursal, null, 'entrega');
  v_habilitar_colaborador := public.correo_preferencia_habilitada(
    new.id_sucursal, new.id_colaborador, 'entrega'
  );

  if v_habilitar_sucursal then
    insert into public.cola_correo_entrega (
      id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
    ) values (
      new.id_entrega, 'sucursal', v_correo_sucursal, v_sucursal, v_colaborador, new.fecha_entrega,
      case when v_correo_sucursal is null then 'SIN_DESTINATARIO' else 'PENDIENTE' end
    );
  end if;

  if v_habilitar_colaborador then
    insert into public.cola_correo_entrega (
      id_entrega, destinatario_tipo, destinatario, sucursal, colaborador, fecha_entrega, estado
    ) values (
      new.id_entrega, 'colaborador',
      case when lower(v_correo_colaborador) = lower(v_correo_sucursal) then null
           else v_correo_colaborador end,
      v_sucursal, v_colaborador, new.fecha_entrega,
      case when v_correo_colaborador is null then 'SIN_DESTINATARIO'
           when lower(v_correo_colaborador) = lower(v_correo_sucursal) then 'MISMO_DESTINATARIO'
           else 'PENDIENTE' end
    );
  end if;
  return new;
end;
$function$;
revoke all on function public.encolar_correo_entrega() from public, anon, authenticated;

create or replace function public.encolar_correo_salida()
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
  v_habilitar_sucursal boolean;
  v_habilitar_colaborador boolean;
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
  v_habilitar_sucursal := public.correo_preferencia_habilitada(new.id_sucursal_origen, null, 'salida');

  if v_habilitar_sucursal then
    insert into public.cola_correo_salida (
      id_salida, destinatario_tipo, destinatario, sucursal, colaborador, fecha_salida,
      movimiento, motivo, prenda, talla, cantidad, estado
    ) values (
      new.id_salida, 'sucursal', v_correo_sucursal, v_sucursal, v_colaborador, new.fecha_salida,
      new.tipo_salida, v_motivo, v_prenda, new.talla, new.cantidad,
      case when v_correo_sucursal is null then 'SIN_DESTINATARIO' else 'PENDIENTE' end
    );
  end if;

  if new.id_colaborador is not null then
    v_habilitar_colaborador := public.correo_preferencia_habilitada(
      new.id_sucursal_origen, new.id_colaborador, 'salida'
    );
    if v_habilitar_colaborador then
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
  end if;
  return new;
end;
$function$;
revoke all on function public.encolar_correo_salida() from public, anon, authenticated;
