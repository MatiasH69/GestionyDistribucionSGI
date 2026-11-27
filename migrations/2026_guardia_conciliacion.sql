-- Primera etapa conservadora, solo para Testeo.
-- Requiere 2026_conteo_inicial_conciliacion.sql.
-- No clasifica movimientos: cualquier cambio posterior impide verificar el saldo.

begin;

create table public.conciliacion_cambio_observado (
  id bigint generated always as identity primary key,
  transaccion bigint not null,
  id_sucursal integer,
  id_producto integer,
  talla text,
  componente text not null check (componente in ('STOCK', 'DOTACION', 'TRUNCADO')),
  id_colaborador integer,
  variacion bigint,
  check ((componente = 'STOCK' and id_colaborador is null)
      or componente = 'DOTACION'
      or (componente = 'TRUNCADO' and id_colaborador is null))
);
create index conciliacion_cambio_observado_clave
  on public.conciliacion_cambio_observado (id_sucursal, id_producto, talla);

create table public.conciliacion_corte_guardia (
  id_conteo bigint primary key references public.conteo_inicial_conciliacion(id),
  transaccion bigint not null,
  instantanea_transacciones txid_snapshot not null,
  ultimo_cambio bigint not null,
  conteo jsonb not null
);

create table public.conciliacion_traslado_corte (
  id_cambio bigint not null references public.conciliacion_cambio_observado(id),
  id_conteo bigint not null references public.conteo_inicial_conciliacion(id),
  id_movimiento integer not null references public.colaborador_movimiento(id_movimiento),
  primary key (id_cambio, id_conteo)
);

alter table public.conciliacion_cambio_observado enable row level security;
alter table public.conciliacion_corte_guardia enable row level security;
alter table public.conciliacion_traslado_corte enable row level security;
revoke all on public.conciliacion_cambio_observado, public.conciliacion_corte_guardia,
  public.conciliacion_traslado_corte
  from public, anon, authenticated, service_role;
grant select on public.conciliacion_cambio_observado, public.conciliacion_corte_guardia,
  public.conciliacion_traslado_corte
  to service_role;

create function public.conciliacion_registrar_cambio_observado()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public
as $function$
declare
  v_sucursal integer;
  v_dotacion record;
begin
  if tg_op = 'TRUNCATE' then
    insert into public.conciliacion_cambio_observado
      (transaccion, componente, variacion)
    values (txid_current(), 'TRUNCADO', null);
    return null;
  end if;
  if tg_table_name = 'inventario_stock' then
    if tg_op = 'UPDATE' and
       (old.id_sucursal, old.id_producto, old.talla)
         is not distinct from (new.id_sucursal, new.id_producto, new.talla) then
      if old.cantidad_disponible is distinct from new.cantidad_disponible then
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, variacion)
        values (txid_current(), new.id_sucursal, new.id_producto, new.talla, 'STOCK',
                new.cantidad_disponible::bigint - old.cantidad_disponible::bigint);
      end if;
    else
      if tg_op <> 'INSERT' then
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, variacion)
        values (txid_current(), old.id_sucursal, old.id_producto, old.talla,
                'STOCK', -old.cantidad_disponible::bigint);
      end if;
      if tg_op <> 'DELETE' then
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, variacion)
        values (txid_current(), new.id_sucursal, new.id_producto, new.talla,
                'STOCK', new.cantidad_disponible::bigint);
      end if;
    end if;
  elsif tg_table_name = 'colaborador_stock_dotacion' then
    if tg_op = 'UPDATE' and
       (old.id_colaborador, old.id_producto, old.talla)
         is not distinct from (new.id_colaborador, new.id_producto, new.talla) then
      if old.cantidad_en_uso is distinct from new.cantidad_en_uso then
        select id_sucursal into v_sucursal from public.colaborador
        where id_colaborador = new.id_colaborador;
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, id_colaborador, variacion)
        values (txid_current(), v_sucursal, new.id_producto, new.talla, 'DOTACION',
                new.id_colaborador, new.cantidad_en_uso::bigint - old.cantidad_en_uso::bigint);
      end if;
    else
      if tg_op <> 'INSERT' then
        select id_sucursal into v_sucursal from public.colaborador
        where id_colaborador = old.id_colaborador;
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, id_colaborador, variacion)
        values (txid_current(), v_sucursal, old.id_producto, old.talla, 'DOTACION',
                old.id_colaborador, -old.cantidad_en_uso::bigint);
      end if;
      if tg_op <> 'DELETE' then
        select id_sucursal into v_sucursal from public.colaborador
        where id_colaborador = new.id_colaborador;
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, id_colaborador, variacion)
        values (txid_current(), v_sucursal, new.id_producto, new.talla, 'DOTACION',
                new.id_colaborador, new.cantidad_en_uso::bigint);
      end if;
    end if;
  elsif tg_table_name = 'colaborador' then
    if tg_op = 'DELETE' then
      for v_dotacion in
        select id_producto, talla, cantidad_en_uso
        from public.colaborador_stock_dotacion
        where id_colaborador = old.id_colaborador
      loop
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, id_colaborador, variacion)
        values (txid_current(), old.id_sucursal, v_dotacion.id_producto, v_dotacion.talla,
                'DOTACION', old.id_colaborador, -v_dotacion.cantidad_en_uso::bigint);
      end loop;
      insert into public.conciliacion_cambio_observado
        (transaccion, id_sucursal, componente, id_colaborador, variacion)
      values (txid_current(), old.id_sucursal, 'DOTACION', old.id_colaborador, null);
    elsif old.id_sucursal is distinct from new.id_sucursal then
      for v_dotacion in
        select id_producto, talla, cantidad_en_uso
        from public.colaborador_stock_dotacion
        where id_colaborador = new.id_colaborador and cantidad_en_uso is distinct from 0
      loop
        insert into public.conciliacion_cambio_observado
          (transaccion, id_sucursal, id_producto, talla, componente, id_colaborador, variacion)
        values
          (txid_current(), old.id_sucursal, v_dotacion.id_producto, v_dotacion.talla,
           'DOTACION', new.id_colaborador, -v_dotacion.cantidad_en_uso::bigint),
          (txid_current(), new.id_sucursal, v_dotacion.id_producto, v_dotacion.talla,
           'DOTACION', new.id_colaborador, v_dotacion.cantidad_en_uso::bigint);
      end loop;
      -- El conteo físico puede incluir prendas sin una fila de dotación registrada.
      insert into public.conciliacion_cambio_observado
        (transaccion, id_sucursal, componente, id_colaborador, variacion)
      values
        (txid_current(), old.id_sucursal, 'DOTACION', new.id_colaborador, null),
        (txid_current(), new.id_sucursal, 'DOTACION', new.id_colaborador, null);
    elsif old.activo is distinct from new.activo then
      insert into public.conciliacion_cambio_observado
        (transaccion, id_sucursal, componente, id_colaborador, variacion)
      values (txid_current(), new.id_sucursal, 'DOTACION', new.id_colaborador, null);
    end if;
  end if;
  return null;
end;
$function$;

create trigger conciliacion_observar_stock
after insert or update or delete on public.inventario_stock
for each row execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_dotacion
after insert or update or delete on public.colaborador_stock_dotacion
for each row execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_traslado
after update of id_sucursal, activo on public.colaborador
for each row execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_colaborador_eliminado
after delete on public.colaborador
for each row execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_stock_truncado
after truncate on public.inventario_stock
for each statement execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_dotacion_truncada
after truncate on public.colaborador_stock_dotacion
for each statement execute function public.conciliacion_registrar_cambio_observado();
create trigger conciliacion_observar_colaboradores_truncados
after truncate on public.colaborador
for each statement execute function public.conciliacion_registrar_cambio_observado();

create function public.conciliacion_registrar_corte_guardia()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public
as $function$
begin
  if old.estado <> 'APROBADO' and new.estado = 'APROBADO' then
    lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion in share mode;
    if public.instantanea_conteo_inicial(new.id_sucursal, new.id_producto, new.talla)
       <> new.instantanea then
      raise exception using errcode = 'P0001', message = 'La instantánea del conteo está desactualizada.';
    end if;
    insert into public.conciliacion_corte_guardia
      (id_conteo, transaccion, instantanea_transacciones, ultimo_cambio, conteo)
    select new.id, txid_current(), txid_current_snapshot(), coalesce(max(id), 0),
      jsonb_build_object(
        'id_sucursal', new.id_sucursal, 'id_producto', new.id_producto, 'talla', new.talla,
        'instantanea', new.instantanea, 'stock_contado', new.stock_contado,
        'dotacion_contada', new.dotacion_contada
      )
    from public.conciliacion_cambio_observado;
  end if;
  return null;
end;
$function$;
create trigger conciliacion_registrar_corte_guardia
after update of estado on public.conteo_inicial_conciliacion
for each row execute function public.conciliacion_registrar_corte_guardia();

-- Una respuesta verificable solo se devuelve si no hubo cambios observados.
create function public.consultar_guardia_conciliacion(p_id bigint)
returns jsonb language plpgsql stable security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_resultado jsonb;
begin
  if p_id is null or p_id <= 0 then
    raise exception using errcode = 'P0001', message = 'ID de conteo inválido.';
  end if;
  select case
    when c.estado <> 'APROBADO' then
      jsonb_build_object('estado', 'NO_APROBADO')
    when g.id_conteo is null then
      jsonb_build_object('estado', 'SIN_COBERTURA')
    when g.conteo <> jsonb_build_object(
      'id_sucursal', c.id_sucursal, 'id_producto', c.id_producto, 'talla', c.talla,
      'instantanea', c.instantanea, 'stock_contado', c.stock_contado,
      'dotacion_contada', c.dotacion_contada
    ) then jsonb_build_object('estado', 'CONTEO_MODIFICADO')
    when exists (
      select 1 from public.conciliacion_cambio_observado m
      where (m.id_sucursal = c.id_sucursal or m.id_sucursal is null)
        and (m.id_producto = c.id_producto or m.id_producto is null)
        and (m.talla = c.talla or m.talla is null)
        and ((m.transaccion = g.transaccion and m.id > g.ultimo_cambio)
          or (m.transaccion <> g.transaccion
              and not txid_visible_in_snapshot(m.transaccion, g.instantanea_transacciones)))
    ) then jsonb_build_object('estado', 'CAMBIOS_NO_CLASIFICADOS')
    else jsonb_build_object(
      'estado', 'SIN_CAMBIOS',
      'stock_inicial', c.stock_contado,
      'dotacion_inicial', c.dotacion_contada
    )
  end
  into v_resultado
  from public.conteo_inicial_conciliacion c
  left join public.conciliacion_corte_guardia g on g.id_conteo = c.id
  where c.id = p_id;
  if not found then
    raise exception using errcode = 'P0002', message = 'Conteo no encontrado.';
  end if;
  return v_resultado;
end;
$function$;

revoke all on function public.conciliacion_registrar_cambio_observado(),
  public.conciliacion_registrar_corte_guardia(),
  public.consultar_guardia_conciliacion(bigint)
  from public, anon, authenticated;
grant execute on function public.consultar_guardia_conciliacion(bigint) to service_role;

commit;
