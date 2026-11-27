-- Aplicar primero en Testeo después de las migraciones de transferencias y trazabilidad.
-- No reconstruye la dotación de traslados anteriores.

create table public.traslado_dotacion_registro (
  id_movimiento integer primary key references public.colaborador_movimiento(id_movimiento),
  fecha_registro timestamptz not null default clock_timestamp()
);

create table public.traslado_dotacion_detalle (
  id_movimiento integer not null references public.traslado_dotacion_registro(id_movimiento),
  id_producto integer not null references public.producto_catalogo(id_producto),
  talla text not null,
  cantidad bigint not null check (cantidad > 0),
  primary key (id_movimiento, id_producto, talla)
);

alter table public.traslado_dotacion_registro enable row level security;
alter table public.traslado_dotacion_detalle enable row level security;
revoke all on public.traslado_dotacion_registro, public.traslado_dotacion_detalle
  from public, anon, authenticated;
grant select, insert on public.traslado_dotacion_registro, public.traslado_dotacion_detalle
  to service_role;

create function public.registrar_dotacion_trasladada()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
begin
  -- El traslado normal ya bloquea la fila del colaborador hasta finalizar.
  insert into public.traslado_dotacion_registro (id_movimiento)
  values (new.id_movimiento);

  insert into public.traslado_dotacion_detalle (id_movimiento, id_producto, talla, cantidad)
  select new.id_movimiento, d.id_producto, d.talla::text, sum(d.cantidad_en_uso)::bigint
  from public.colaborador_stock_dotacion d
  where d.id_colaborador = new.id_colaborador and d.cantidad_en_uso > 0
  group by d.id_producto, d.talla;
  return new;
end;
$function$;

create trigger registrar_dotacion_trasladada
after insert on public.colaborador_movimiento
for each row execute function public.registrar_dotacion_trasladada();
revoke all on function public.registrar_dotacion_trasladada() from public, anon, authenticated;

-- Revalidar la sucursal después de esperar por el bloqueo del colaborador.
-- Una entrega o devolución iniciada antes del traslado no puede concluir en la sede anterior.
create or replace function public.validar_colaborador_activo_para_dotacion()
returns trigger language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_colaborador_activo boolean;
  v_id_sucursal integer;
  v_sucursal_esperada text;
begin
  select employee.activo, employee.id_sucursal
  into v_colaborador_activo, v_id_sucursal
  from public.colaborador as employee
  where employee.id_colaborador = new.id_colaborador
  for no key update;

  if not found or not coalesce(v_colaborador_activo, false) then
    raise exception using errcode = 'P0001',
      message = 'No se puede asignar dotación a un colaborador desvinculado o inexistente.';
  end if;

  v_sucursal_esperada := nullif(current_setting('sgi.dotacion_sucursal', true), '');
  if v_sucursal_esperada is not null and v_id_sucursal <> v_sucursal_esperada::integer then
    raise exception using errcode = 'P0001',
      message = 'La sucursal del colaborador cambió durante la operación. Vuelve a intentarlo.';
  end if;
  return new;
end;
$function$;
revoke all on function public.validar_colaborador_activo_para_dotacion() from public, anon, authenticated;

create or replace function public.registrar_entrega_masiva_trazable_atomica(
  p_id_colaborador integer, p_items jsonb, p_id_usuario_despacha uuid,
  p_id_sucursal integer, p_motivo text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_result jsonb;
  v_id_entrega integer;
  v_sucursal_anterior text := current_setting('sgi.dotacion_sucursal', true);
begin
  if p_motivo is not null and length(p_motivo) > 500 then
    raise exception using errcode = 'P0001', message = 'El motivo de la entrega no puede superar 500 caracteres.';
  end if;
  perform set_config('sgi.dotacion_sucursal', coalesce(p_id_sucursal::text, ''), true);
  v_result := public.registrar_entrega_masiva_atomica(
    p_id_colaborador, p_items, p_id_usuario_despacha, p_id_sucursal
  );
  perform set_config('sgi.dotacion_sucursal', coalesce(v_sucursal_anterior, ''), true);
  v_id_entrega := nullif(v_result ->> 'id_entrega', '')::integer;
  if v_result ->> 'status' <> 'success' or v_id_entrega is null then
    raise exception using errcode = 'P0001',
      message = 'La entrega no devolvió un identificador válido para registrar su motivo.';
  end if;
  update public.entrega_insumo
  set motivo = coalesce(nullif(btrim(p_motivo), ''), 'Entrega de dotación')
  where id_entrega = v_id_entrega;
  if not found then
    raise exception using errcode = 'P0001', message = 'No se pudo guardar el motivo de la entrega.';
  end if;
  return v_result;
end;
$function$;

create or replace function public.registrar_salida_stock_trazable_atomico(
  p_origen text, p_id_colaborador integer, p_id_usuario uuid, p_id_producto integer,
  p_talla text, p_cantidad integer, p_id_sucursal integer, p_tipo_salida text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_result jsonb;
  v_sucursal_anterior text := current_setting('sgi.dotacion_sucursal', true);
begin
  perform set_config('sgi.movement_actor', coalesce(p_id_usuario::text, ''), true);
  perform set_config('sgi.movement_employee',
    case when p_origen = 'dotacion' then coalesce(p_id_colaborador::text, '') else '' end, true);
  perform set_config('sgi.movement_reason', coalesce(p_tipo_salida, ''), true);
  perform set_config('sgi.dotacion_sucursal',
    case when p_origen = 'dotacion' then coalesce(p_id_sucursal::text, '') else '' end, true);
  v_result := public.registrar_stock_out_atomico(
    p_origen, p_id_colaborador, p_id_usuario, p_id_producto, p_talla,
    p_cantidad, p_id_sucursal, p_tipo_salida
  );
  perform set_config('sgi.dotacion_sucursal', coalesce(v_sucursal_anterior, ''), true);
  if p_origen = 'dotacion' and p_tipo_salida = 'Devolucion conforme a Stock'
     and v_result ->> 'status' = 'success' then
    insert into public.salida_stock (
      id_sucursal_origen, tipo_salida, id_producto, talla, cantidad,
      id_colaborador, id_usuario, motivo
    ) values (
      p_id_sucursal, p_tipo_salida, p_id_producto, p_talla, p_cantidad,
      p_id_colaborador, p_id_usuario, p_tipo_salida
    );
  end if;
  return v_result;
end;
$function$;

revoke all on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text)
  from public, anon, authenticated;
revoke all on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.registrar_entrega_masiva_trazable_atomica(integer, jsonb, uuid, integer, text)
  to service_role;
grant execute on function public.registrar_salida_stock_trazable_atomico(text, integer, uuid, integer, text, integer, integer, text)
  to service_role;
