-- Adds a recoverable catalog deactivation and protects historical product data.
-- Apply only to the isolated test project first.

alter table public.producto_catalogo
  add column if not exists activo boolean not null default true;

create or replace function public.actualizar_producto_catalogo_atomico(
  p_id_producto integer,
  p_nombre_item text,
  p_categoria text,
  p_tipo_prenda text,
  p_talla text,
  p_precio_unitario numeric,
  p_tiene_variacion_genero boolean,
  p_id_usuario uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_producto public.producto_catalogo%rowtype;
  v_nombre_item text;
  v_categoria text;
  v_talla text;
begin
  v_nombre_item := pg_catalog.btrim(p_nombre_item);
  v_categoria := pg_catalog.btrim(p_categoria);
  v_talla := pg_catalog.btrim(p_talla);

  if p_id_producto is null or p_id_producto <= 0
     or v_nombre_item is null or v_nombre_item = ''
     or v_categoria is null or v_categoria = ''
     or p_tipo_prenda is null
     or p_tipo_prenda not in ('Superior', 'Inferior', 'Calzado', 'Accesorio')
     or v_talla is null or v_talla = ''
     or p_precio_unitario is null or p_precio_unitario < 0
     or p_tiene_variacion_genero is null
     or p_id_usuario is null then
    raise exception using errcode = 'P0001', message = 'Los datos del producto son inválidos.';
  end if;

  if not exists (
    select 1
    from public.sucursal_usuaria as account
    where account.id_usuario = p_id_usuario
      and account.estado
      and account.rol = 'admin'
  ) then
    raise exception using errcode = 'P0001', message = 'Solo un administrador activo puede editar el catálogo.';
  end if;

  select * into v_producto
  from public.producto_catalogo
  where id_producto = p_id_producto
  for update;

  if not found then
    raise exception using errcode = 'P0002', message = 'Producto no encontrado.';
  end if;

  if v_producto.nombre_item is distinct from v_nombre_item
     or v_producto.categoria is distinct from v_categoria
     or v_producto.tipo_prenda is distinct from p_tipo_prenda
     or v_producto.talla is distinct from v_talla
     or v_producto.precio_unitario is distinct from p_precio_unitario
     or v_producto.tiene_variacion_genero is distinct from p_tiene_variacion_genero then
    if exists (
      select 1 from public.inventario_stock where id_producto = p_id_producto
    ) or exists (
      select 1 from public.detalle_factura where id_producto = p_id_producto
    ) or exists (
      select 1 from public.detalle_entrega where id_producto = p_id_producto
    ) or exists (
      select 1 from public.colaborador_stock_dotacion where id_producto = p_id_producto
    ) or exists (
      select 1 from public.salida_stock where id_producto = p_id_producto
    ) or exists (
      select 1 from public.transferencia_producto where id_producto = p_id_producto
    ) or exists (
      select 1 from public.transferencia_stock_solicitud where id_producto = p_id_producto
    ) or exists (
      select 1 from public.transferencia_lote_detalle where id_producto = p_id_producto
    ) or exists (
      select 1 from public.anulacion_factura_detalle_revision where id_producto = p_id_producto
    ) then
      raise exception using
        errcode = 'P0001',
        message = 'El producto ya tiene inventario o historial; sus datos no se pueden editar. Desactívalo y crea otro producto para conservar la trazabilidad.';
    end if;
  end if;

  update public.producto_catalogo
  set nombre_item = v_nombre_item,
      categoria = v_categoria,
      tipo_prenda = p_tipo_prenda,
      talla = v_talla,
      precio_unitario = p_precio_unitario,
      tiene_variacion_genero = p_tiene_variacion_genero
  where id_producto = p_id_producto
  returning * into v_producto;

  return pg_catalog.to_jsonb(v_producto);
end;
$function$;

create or replace function public.proteger_producto_catalogo_usado()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  if new.id_producto is distinct from old.id_producto then
    raise exception using
      errcode = 'P0001',
      message = 'No se puede cambiar el ID de un producto del catálogo.';
  end if;

  if new.nombre_item is distinct from old.nombre_item
     or new.categoria is distinct from old.categoria
     or new.tipo_prenda is distinct from old.tipo_prenda
     or new.talla is distinct from old.talla
     or new.precio_unitario is distinct from old.precio_unitario
     or new.tiene_variacion_genero is distinct from old.tiene_variacion_genero then
    if exists (
      select 1 from public.inventario_stock where id_producto = old.id_producto
    ) or exists (
      select 1 from public.detalle_factura where id_producto = old.id_producto
    ) or exists (
      select 1 from public.detalle_entrega where id_producto = old.id_producto
    ) or exists (
      select 1 from public.colaborador_stock_dotacion where id_producto = old.id_producto
    ) or exists (
      select 1 from public.salida_stock where id_producto = old.id_producto
    ) or exists (
      select 1 from public.transferencia_producto where id_producto = old.id_producto
    ) or exists (
      select 1 from public.transferencia_stock_solicitud where id_producto = old.id_producto
    ) or exists (
      select 1 from public.transferencia_lote_detalle where id_producto = old.id_producto
    ) or exists (
      select 1 from public.anulacion_factura_detalle_revision where id_producto = old.id_producto
    ) then
      raise exception using
        errcode = 'P0001',
        message = 'El producto ya tiene inventario o historial; sus datos no se pueden editar. Desactívalo y crea otro producto para conservar la trazabilidad.';
    end if;
  end if;

  return new;
end;
$function$;

drop trigger if exists proteger_producto_catalogo_usado
  on public.producto_catalogo;

create trigger proteger_producto_catalogo_usado
before update on public.producto_catalogo
for each row
execute function public.proteger_producto_catalogo_usado();

create or replace function public.bloquear_borrado_producto_catalogo()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  raise exception using
    errcode = 'P0001',
    message = 'Los productos no se borran físicamente; utiliza la baja lógica del catálogo.';
end;
$function$;

drop trigger if exists bloquear_borrado_producto_catalogo
  on public.producto_catalogo;

create trigger bloquear_borrado_producto_catalogo
before delete on public.producto_catalogo
for each row
execute function public.bloquear_borrado_producto_catalogo();

create or replace function public.validar_producto_activo_en_factura()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_activo boolean;
begin
  select product.activo
  into v_activo
  from public.producto_catalogo as product
  where product.id_producto = new.id_producto
  for update;

  if not found or not coalesce(v_activo, false) then
    raise exception using
      errcode = 'P0001',
      message = 'No se pueden agregar productos inactivos a una factura.';
  end if;

  return new;
end;
$function$;

drop trigger if exists validar_producto_activo_en_factura
  on public.detalle_factura;

create trigger validar_producto_activo_en_factura
before insert or update on public.detalle_factura
for each row
execute function public.validar_producto_activo_en_factura();

revoke all on function public.actualizar_producto_catalogo_atomico(integer, text, text, text, text, numeric, boolean, uuid) from public, anon, authenticated;
grant execute on function public.actualizar_producto_catalogo_atomico(integer, text, text, text, text, numeric, boolean, uuid) to service_role;
