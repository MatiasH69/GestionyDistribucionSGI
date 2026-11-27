-- Primera etapa del corte físico, solo para Testeo.
-- No modifica inventario ni calcula movimientos posteriores al corte.

create table public.conteo_inicial_conciliacion (
  id bigint generated always as identity primary key,
  clave_inicio uuid not null unique,
  id_sucursal integer not null references public.sucursal_usuaria(id_suc),
  id_producto integer not null references public.producto_catalogo(id_producto),
  talla text not null check (length(btrim(talla)) between 1 and 100),
  id_usuario_inicia uuid not null references public.sucursal_usuaria(id_usuario),
  fecha_inicio timestamptz not null default clock_timestamp(),
  instantanea jsonb not null,
  estado text not null default 'BORRADOR'
    check (estado in ('BORRADOR', 'PENDIENTE', 'APROBADO', 'RECHAZADO', 'CANCELADO')),
  clave_envio uuid unique,
  id_usuario_envia uuid references public.sucursal_usuaria(id_usuario),
  stock_contado integer check (stock_contado >= 0),
  dotacion_contada jsonb,
  fecha_envio timestamptz,
  clave_resolucion uuid unique,
  id_usuario_resuelve uuid references public.sucursal_usuaria(id_usuario),
  fecha_resolucion timestamptz,
  observacion text,
  check (
    (estado = 'BORRADOR' and clave_envio is null and id_usuario_envia is null and stock_contado is null
      and dotacion_contada is null and fecha_envio is null)
    or (estado in ('PENDIENTE', 'APROBADO', 'RECHAZADO')
      and clave_envio is not null and id_usuario_envia is not null and stock_contado is not null
      and dotacion_contada is not null and fecha_envio is not null)
    or estado = 'CANCELADO'
  ),
  check (
    (estado in ('BORRADOR', 'PENDIENTE') and clave_resolucion is null
      and id_usuario_resuelve is null and fecha_resolucion is null)
    or (estado in ('APROBADO', 'RECHAZADO', 'CANCELADO') and clave_resolucion is not null
      and id_usuario_resuelve is not null and fecha_resolucion is not null)
  )
);
create unique index conteo_inicial_conciliacion_abierto
  on public.conteo_inicial_conciliacion (id_sucursal, id_producto, talla)
  where estado in ('BORRADOR', 'PENDIENTE');

alter table public.conteo_inicial_conciliacion enable row level security;
revoke all on public.conteo_inicial_conciliacion from public, anon, authenticated;
grant select, insert, update on public.conteo_inicial_conciliacion to service_role;
grant usage, select on sequence public.conteo_inicial_conciliacion_id_seq to service_role;

-- El llamado r bloquea las tres tablas antes de tomar o comparar esta instantánea.
create function public.instantanea_conteo_inicial(p_sucursal integer, p_producto integer, p_talla text)
returns jsonb language sql stable security invoker
set search_path = pg_catalog, public
as $function$
  select jsonb_build_object(
    'stock', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id_stock, 'cantidad', s.cantidad_disponible, 'version', s.xmin::text
      ) order by s.id_stock)
      from public.inventario_stock s
      where s.id_sucursal = p_sucursal and s.id_producto = p_producto and s.talla = p_talla
    ), '[]'::jsonb),
    'colaboradores', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id_colaborador, 'nombre', c.nombre, 'apellido', c.apellido,
        'activo', c.activo, 'version', c.xmin::text
      ) order by c.id_colaborador)
      from public.colaborador c
      where c.id_sucursal = p_sucursal and (
        c.activo or exists (
          select 1 from public.colaborador_stock_dotacion d
          where d.id_colaborador = c.id_colaborador and d.id_producto = p_producto
            and d.talla = p_talla and d.cantidad_en_uso > 0
        )
      )
    ), '[]'::jsonb),
    'dotacion', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', d.id_colaborador_stock, 'colaborador', d.id_colaborador,
        'cantidad', d.cantidad_en_uso, 'version', d.xmin::text
      ) order by d.id_colaborador_stock)
      from public.colaborador_stock_dotacion d
      join public.colaborador c on c.id_colaborador = d.id_colaborador
      where c.id_sucursal = p_sucursal and d.id_producto = p_producto and d.talla = p_talla
    ), '[]'::jsonb)
  );
$function$;
revoke all on function public.instantanea_conteo_inicial(integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.instantanea_conteo_inicial(integer, integer, text) to service_role;

create function public.iniciar_conteo_inicial(
  p_clave uuid, p_sucursal integer, p_producto integer, p_talla text, p_usuario uuid
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_conteo public.conteo_inicial_conciliacion%rowtype;
  v_instantanea jsonb;
begin
  if p_clave is null or p_sucursal is null or p_sucursal <= 0
     or p_producto is null or p_producto <= 0 or p_talla is null
     or length(btrim(p_talla)) not between 1 and 100 or p_usuario is null then
    raise exception using errcode = 'P0001', message = 'Datos de conteo inválidos.';
  end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_usuario and estado and (id_suc = p_sucursal or rol = 'admin')
  ) then
    raise exception using errcode = '42501', message = 'Sin acceso a la sucursal.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('conteo-inicio:' || p_clave::text, 0));
  select * into v_conteo from public.conteo_inicial_conciliacion where clave_inicio = p_clave;
  if found then
    if v_conteo.id_sucursal <> p_sucursal or v_conteo.id_producto <> p_producto
       or v_conteo.talla <> btrim(p_talla) or v_conteo.id_usuario_inicia <> p_usuario then
      raise exception using errcode = 'P0001', message = 'La clave de conteo ya fue utilizada.';
    end if;
    return jsonb_build_object('status', 'success', 'id', v_conteo.id);
  end if;
  if not exists (select 1 from public.producto_catalogo where id_producto = p_producto) then
    raise exception using errcode = 'P0001', message = 'Producto no encontrado.';
  end if;

  lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion in share mode;
  v_instantanea := public.instantanea_conteo_inicial(p_sucursal, p_producto, btrim(p_talla));
  if jsonb_array_length(v_instantanea -> 'stock') > 1 then
    raise exception using errcode = 'P0001', message = 'Hay registros de stock duplicados para esta prenda.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(v_instantanea -> 'dotacion') d
    group by d ->> 'colaborador' having count(*) > 1
  ) then
    raise exception using errcode = 'P0001', message = 'Hay registros de dotación duplicados para esta prenda.';
  end if;
  insert into public.conteo_inicial_conciliacion (
    clave_inicio, id_sucursal, id_producto, talla, id_usuario_inicia, instantanea
  ) values (p_clave, p_sucursal, p_producto, btrim(p_talla), p_usuario, v_instantanea)
  returning * into v_conteo;
  return jsonb_build_object('status', 'success', 'id', v_conteo.id);
end;
$function$;

create function public.enviar_conteo_inicial(
  p_clave uuid, p_id bigint, p_usuario uuid, p_stock integer, p_dotacion jsonb
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_conteo public.conteo_inicial_conciliacion%rowtype;
  v_actual jsonb;
  v_normalizada jsonb;
begin
  if p_clave is null or p_id is null or p_id <= 0 or p_usuario is null
     or p_stock is null or p_stock < 0 or jsonb_typeof(p_dotacion) is distinct from 'array' then
    raise exception using errcode = 'P0001', message = 'Datos de conteo inválidos.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_dotacion) x
    where jsonb_typeof(x) <> 'object'
       or jsonb_typeof(x -> 'id_colaborador') is distinct from 'number'
       or jsonb_typeof(x -> 'cantidad') is distinct from 'number'
       or x ->> 'id_colaborador' !~ '^[1-9][0-9]{0,9}$'
       or x ->> 'cantidad' !~ '^(0|[1-9][0-9]{0,9})$'
  ) then
    raise exception using errcode = 'P0001', message = 'La dotación contada no es válida.';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_dotacion) x
    where (x ->> 'id_colaborador')::numeric > 2147483647
       or (x ->> 'cantidad')::numeric > 2147483647
  ) then
    raise exception using errcode = 'P0001', message = 'La dotación contada no es válida.';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id_colaborador', (x ->> 'id_colaborador')::integer,
    'cantidad', (x ->> 'cantidad')::integer
  ) order by (x ->> 'id_colaborador')::integer), '[]'::jsonb)
  into v_normalizada from jsonb_array_elements(p_dotacion) x;
  if exists (
    select 1 from jsonb_array_elements(v_normalizada) x
    group by x ->> 'id_colaborador' having count(*) > 1
  ) then
    raise exception using errcode = 'P0001', message = 'Hay colaboradores repetidos en el conteo.';
  end if;
  select * into v_conteo from public.conteo_inicial_conciliacion where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Conteo no encontrado.'; end if;
  if not exists (
    select 1 from public.sucursal_usuaria
    where id_usuario = p_usuario and estado
      and (id_suc = v_conteo.id_sucursal or rol = 'admin')
  ) then
    raise exception using errcode = '42501', message = 'Sin acceso a la sucursal.';
  end if;
  if v_conteo.clave_envio = p_clave then
    if v_conteo.stock_contado <> p_stock or v_conteo.dotacion_contada <> v_normalizada
       or v_conteo.id_usuario_envia <> p_usuario then
      raise exception using errcode = 'P0001', message = 'La clave de envío ya fue utilizada.';
    end if;
    return jsonb_build_object('status', 'success', 'id', p_id);
  end if;
  if v_conteo.estado <> 'BORRADOR' then
    raise exception using errcode = 'P0001', message = 'El conteo no está en borrador.';
  end if;
  lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion in share mode;
  v_actual := public.instantanea_conteo_inicial(v_conteo.id_sucursal, v_conteo.id_producto, v_conteo.talla);
  if v_actual <> v_conteo.instantanea then
    raise exception using errcode = 'P0001',
      message = 'El inventario o la dotación cambió desde el inicio. Cancela y realiza un nuevo conteo.';
  end if;
  if (select count(*) from jsonb_array_elements(v_normalizada))
       <> jsonb_array_length(v_actual -> 'colaboradores')
     or exists (
       select 1 from jsonb_array_elements(v_actual -> 'colaboradores') c
       where not exists (
         select 1 from jsonb_array_elements(v_normalizada) x
         where x ->> 'id_colaborador' = c ->> 'id'
       )
     ) then
    raise exception using errcode = 'P0001', message = 'Debes contar a todos los colaboradores indicados.';
  end if;
  update public.conteo_inicial_conciliacion
  set estado = 'PENDIENTE', clave_envio = p_clave, id_usuario_envia = p_usuario, stock_contado = p_stock,
      dotacion_contada = v_normalizada, fecha_envio = clock_timestamp()
  where id = p_id;
  return jsonb_build_object('status', 'success', 'id', p_id);
end;
$function$;

create function public.resolver_conteo_inicial(
  p_clave uuid, p_id bigint, p_usuario uuid, p_estado text, p_observacion text
)
returns jsonb language plpgsql security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_conteo public.conteo_inicial_conciliacion%rowtype;
  v_admin boolean;
begin
  if p_clave is null or p_id is null or p_id <= 0 or p_usuario is null
     or p_estado is null or p_estado not in ('APROBADO', 'RECHAZADO', 'CANCELADO')
     or length(coalesce(p_observacion, '')) > 1000 then
    raise exception using errcode = 'P0001', message = 'Resolución de conteo inválida.';
  end if;
  select * into v_conteo from public.conteo_inicial_conciliacion where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Conteo no encontrado.'; end if;
  select rol = 'admin' into v_admin from public.sucursal_usuaria
  where id_usuario = p_usuario and estado
    and (id_suc = v_conteo.id_sucursal or rol = 'admin');
  if not found or (p_estado <> 'CANCELADO' and not v_admin) then
    raise exception using errcode = '42501', message = 'Sin permiso para resolver el conteo.';
  end if;
  if v_conteo.clave_resolucion = p_clave then
    if v_conteo.estado <> p_estado or v_conteo.id_usuario_resuelve <> p_usuario
       or coalesce(v_conteo.observacion, '') <> coalesce(btrim(p_observacion), '') then
      raise exception using errcode = 'P0001', message = 'La clave de resolución ya fue utilizada.';
    end if;
    return jsonb_build_object('status', 'success', 'id', p_id);
  end if;
  if (p_estado = 'CANCELADO' and v_conteo.estado not in ('BORRADOR', 'PENDIENTE'))
     or (p_estado <> 'CANCELADO' and v_conteo.estado <> 'PENDIENTE') then
    raise exception using errcode = 'P0001', message = 'El conteo ya no admite esa resolución.';
  end if;
  if p_estado = 'APROBADO' then
    lock table public.inventario_stock, public.colaborador, public.colaborador_stock_dotacion in share mode;
    if public.instantanea_conteo_inicial(v_conteo.id_sucursal, v_conteo.id_producto, v_conteo.talla)
       <> v_conteo.instantanea then
      raise exception using errcode = 'P0001',
        message = 'El inventario o la dotación cambió desde el inicio. Realiza un nuevo conteo.';
    end if;
  end if;
  update public.conteo_inicial_conciliacion
  set estado = p_estado, clave_resolucion = p_clave, id_usuario_resuelve = p_usuario,
      fecha_resolucion = clock_timestamp(), observacion = nullif(btrim(p_observacion), '')
  where id = p_id;
  return jsonb_build_object('status', 'success', 'id', p_id);
end;
$function$;

revoke all on function public.iniciar_conteo_inicial(uuid, integer, integer, text, uuid),
  public.enviar_conteo_inicial(uuid, bigint, uuid, integer, jsonb),
  public.resolver_conteo_inicial(uuid, bigint, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.iniciar_conteo_inicial(uuid, integer, integer, text, uuid),
  public.enviar_conteo_inicial(uuid, bigint, uuid, integer, jsonb),
  public.resolver_conteo_inicial(uuid, bigint, uuid, text, text)
  to service_role;
