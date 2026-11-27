-- Persist trace metadata for movements that previously lacked a complete record.
-- Apply only to the isolated Supabase project first.

alter table public.salida_stock
  add column if not exists id_usuario uuid references public.sucursal_usuaria(id_usuario),
  add column if not exists id_colaborador integer references public.colaborador(id_colaborador),
  add column if not exists motivo text;

alter table public.salida_stock
  drop constraint if exists salida_stock_tipo_salida_check;

alter table public.salida_stock
  add constraint salida_stock_tipo_salida_check
  check (tipo_salida = any (array[
    'Merma por desgaste',
    'Extravio',
    'Renuncia sin devolucion',
    'Transferencia',
    'Devolucion a proveedor',
    'Devolucion conforme a Stock'
  ]));

alter table public.entrega_insumo
  add column if not exists motivo text;

alter table public.entrega_insumo
  alter column motivo set default 'Entrega de dotación';

create or replace function public.completar_trazabilidad_salida_stock()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_id_usuario text;
  v_id_colaborador text;
  v_motivo text;
begin
  v_id_usuario := nullif(pg_catalog.current_setting('sgi.movement_actor', true), '');
  v_id_colaborador := nullif(pg_catalog.current_setting('sgi.movement_employee', true), '');
  v_motivo := nullif(pg_catalog.current_setting('sgi.movement_reason', true), '');

  if new.id_usuario is null and v_id_usuario is not null then
    new.id_usuario := v_id_usuario::uuid;
  end if;
  if new.id_colaborador is null and v_id_colaborador is not null then
    new.id_colaborador := v_id_colaborador::integer;
  end if;
  if new.motivo is null then
    new.motivo := coalesce(v_motivo, new.tipo_salida);
  end if;

  return new;
end;
$function$;

drop trigger if exists completar_trazabilidad_salida_stock
  on public.salida_stock;

create trigger completar_trazabilidad_salida_stock
before insert on public.salida_stock
for each row
execute function public.completar_trazabilidad_salida_stock();

create or replace function public.registrar_salida_stock_trazable_atomico(
  p_origen text,
  p_id_colaborador integer,
  p_id_usuario uuid,
  p_id_producto integer,
  p_talla text,
  p_cantidad integer,
  p_id_sucursal integer,
  p_tipo_salida text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_result jsonb;
begin
  perform pg_catalog.set_config('sgi.movement_actor', coalesce(p_id_usuario::text, ''), true);
  perform pg_catalog.set_config(
    'sgi.movement_employee',
    case when p_origen = 'dotacion' then coalesce(p_id_colaborador::text, '') else '' end,
    true
  );
  perform pg_catalog.set_config('sgi.movement_reason', coalesce(p_tipo_salida, ''), true);

  v_result := public.registrar_stock_out_atomico(
    p_origen,
    p_id_colaborador,
    p_id_usuario,
    p_id_producto,
    p_talla,
    p_cantidad,
    p_id_sucursal,
    p_tipo_salida
  );

  if p_origen = 'dotacion'
     and p_tipo_salida = 'Devolucion conforme a Stock'
     and v_result ->> 'status' = 'success' then
    insert into public.salida_stock (
      id_sucursal_origen,
      tipo_salida,
      id_producto,
      talla,
      cantidad,
      id_colaborador,
      id_usuario,
      motivo
    )
    values (
      p_id_sucursal,
      p_tipo_salida,
      p_id_producto,
      p_talla,
      p_cantidad,
      p_id_colaborador,
      p_id_usuario,
      p_tipo_salida
    );
  end if;

  return v_result;
end;
$function$;

create or replace function public.registrar_salida_por_desvinculacion()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_id_usuario text;
  v_tipo_salida text;
  v_motivo text;
  v_id_sucursal integer;
begin
  if old.cantidad_en_uso <= 0 then
    return old;
  end if;

  v_id_usuario := nullif(pg_catalog.current_setting('sgi.movement_actor', true), '');
  v_tipo_salida := nullif(pg_catalog.current_setting('sgi.movement_type', true), '');
  v_motivo := nullif(pg_catalog.current_setting('sgi.movement_reason', true), '');

  if v_id_usuario is null or v_tipo_salida is null then
    raise exception using
      errcode = 'P0001',
      message = 'La dotación activa solo puede eliminarse mediante el flujo de desvinculación con trazabilidad.';
  end if;
  if v_tipo_salida = 'Renuncia sin devolucion' then
    return old;
  end if;
  if v_tipo_salida <> 'Devolucion conforme a Stock' then
    raise exception using
      errcode = 'P0001',
      message = 'El tipo de movimiento de desvinculación no es válido.';
  end if;

  select employee.id_sucursal
  into v_id_sucursal
  from public.colaborador as employee
  where employee.id_colaborador = old.id_colaborador;

  if not found then
    raise exception using
      errcode = 'P0001',
      message = 'No se pudo determinar la sucursal del colaborador para registrar el movimiento.';
  end if;

  insert into public.salida_stock (
    id_sucursal_origen,
    tipo_salida,
    id_producto,
    talla,
    cantidad,
    id_colaborador,
    id_usuario,
    motivo
  )
  values (
    v_id_sucursal,
    v_tipo_salida,
    old.id_producto,
    old.talla,
    old.cantidad_en_uso,
    old.id_colaborador,
    v_id_usuario::uuid,
    coalesce(v_motivo, v_tipo_salida)
  );

  return old;
end;
$function$;

drop trigger if exists registrar_salida_por_desvinculacion
  on public.colaborador_stock_dotacion;

create trigger registrar_salida_por_desvinculacion
before delete on public.colaborador_stock_dotacion
for each row
execute function public.registrar_salida_por_desvinculacion();

create or replace function public.desvincular_colaborador_trazable_atomico(
  p_id_colaborador integer,
  p_id_usuario uuid,
  p_accion_dotacion text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  perform pg_catalog.set_config('sgi.movement_actor', coalesce(p_id_usuario::text, ''), true);
  perform pg_catalog.set_config('sgi.movement_employee', coalesce(p_id_colaborador::text, ''), true);
  perform pg_catalog.set_config(
    'sgi.movement_type',
    case p_accion_dotacion
      when 'merma' then 'Renuncia sin devolucion'
      when 'stock' then 'Devolucion conforme a Stock'
      else ''
    end,
    true
  );
  perform pg_catalog.set_config(
    'sgi.movement_reason',
    case p_accion_dotacion
      when 'merma' then 'Desvinculación del colaborador: dotación enviada a merma.'
      when 'stock' then 'Desvinculación del colaborador: dotación reintegrada al inventario.'
      else ''
    end,
    true
  );

  return public.desvincular_colaborador_atomico(
    p_id_colaborador,
    p_id_usuario,
    p_accion_dotacion
  );
end;
$function$;

create or replace function public.registrar_entrega_masiva_trazable_atomica(
  p_id_colaborador integer,
  p_items jsonb,
  p_id_usuario_despacha uuid,
  p_id_sucursal integer,
  p_motivo text
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_result jsonb;
  v_id_entrega integer;
begin
  if p_motivo is not null and pg_catalog.length(p_motivo) > 500 then
    raise exception using
      errcode = 'P0001',
      message = 'El motivo de la entrega no puede superar 500 caracteres.';
  end if;

  v_result := public.registrar_entrega_masiva_atomica(
    p_id_colaborador,
    p_items,
    p_id_usuario_despacha,
    p_id_sucursal
  );
  v_id_entrega := nullif(v_result ->> 'id_entrega', '')::integer;

  if v_result ->> 'status' <> 'success' or v_id_entrega is null then
    raise exception using
      errcode = 'P0001',
      message = 'La entrega no devolvió un identificador válido para registrar su motivo.';
  end if;

  update public.entrega_insumo
  set motivo = coalesce(nullif(pg_catalog.btrim(p_motivo), ''), 'Entrega de dotación')
  where id_entrega = v_id_entrega;

  if not found then
    raise exception using
      errcode = 'P0001',
      message = 'No se pudo guardar el motivo de la entrega.';
  end if;

  return v_result;
end;
$function$;

revoke all on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text) from public, anon, authenticated;
revoke all on function public.desvincular_colaborador_trazable_atomico(integer, uuid, text) from public, anon, authenticated;
revoke all on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text) from public, anon, authenticated;

grant execute on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text) to service_role;
grant execute on function public.desvincular_colaborador_trazable_atomico(integer, uuid, text) to service_role;
grant execute on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text) to service_role;
