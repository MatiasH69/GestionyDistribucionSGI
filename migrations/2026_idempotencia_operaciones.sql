-- Prevents a repeated request from applying the same inventory operation twice.
-- Apply only after confirming the isolated Supabase project.

create table public.api_idempotency_request (
  idempotency_key uuid primary key,
  id_usuario uuid not null references public.sucursal_usuaria(id_usuario),
  operacion text not null check (operacion = any (array[
    'factura',
    'entrega',
    'salida',
    'desvinculacion',
    'solicitud_anulacion',
    'resolver_anulacion',
    'transferencia_stock',
    'transferencia_colaborador',
    'resolver_transferencia',
    'crear_lotes_transferencia',
    'resolver_lote_transferencia'
  ])),
  request_hash text not null check (request_hash ~ '^[0-9a-f]{64}$'),
  respuesta jsonb,
  fecha_creacion timestamp with time zone not null default now()
);

alter table public.api_idempotency_request enable row level security;
revoke all on table public.api_idempotency_request from public, anon, authenticated;
grant select, insert, update on table public.api_idempotency_request to service_role;

create or replace function public.ejecutar_operacion_idempotente(
  p_idempotency_key uuid,
  p_id_usuario uuid,
  p_operacion text,
  p_request_hash text,
  p_argumentos jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_reclamo integer;
  v_id_usuario uuid;
  v_operacion text;
  v_request_hash text;
  v_respuesta jsonb;
begin
  if p_idempotency_key is null
     or p_id_usuario is null
     or p_operacion is null
     or p_request_hash is null
     or p_argumentos is null
     or pg_catalog.jsonb_typeof(p_argumentos) <> 'object' then
    raise exception using
      errcode = 'P0001',
      message = 'Los datos de idempotencia son inválidos.';
  end if;

  insert into public.api_idempotency_request (
    idempotency_key, id_usuario, operacion, request_hash
  )
  values (
    p_idempotency_key, p_id_usuario, p_operacion, p_request_hash
  )
  on conflict (idempotency_key) do nothing;

  get diagnostics v_reclamo = row_count;

  if v_reclamo = 0 then
    select id_usuario, operacion, request_hash, respuesta
    into v_id_usuario, v_operacion, v_request_hash, v_respuesta
    from public.api_idempotency_request
    where idempotency_key = p_idempotency_key
    for update;

    if not found
       or v_id_usuario <> p_id_usuario
       or v_operacion <> p_operacion
       or v_request_hash <> p_request_hash
       or v_respuesta is null then
      return pg_catalog.jsonb_build_object(
        '_idempotency_conflict', true,
        'message', 'La clave de operación ya fue utilizada para otra solicitud.'
      );
    end if;

    return v_respuesta;
  end if;

  case p_operacion
    when 'factura' then
      v_respuesta := public.registrar_factura_ingreso_atomica(
        (p_argumentos ->> 'p_correlativo_factura')::integer,
        p_argumentos ->> 'p_rut_proveedor',
        p_argumentos ->> 'p_nombre_proveedor',
        (p_argumentos ->> 'p_id_sucursal')::integer,
        (p_argumentos ->> 'p_id_usuario_registra')::uuid,
        p_argumentos -> 'p_items'
      );
    when 'entrega' then
      v_respuesta := public.registrar_entrega_masiva_trazable_atomica(
        (p_argumentos ->> 'p_id_colaborador')::integer,
        p_argumentos -> 'p_items',
        (p_argumentos ->> 'p_id_usuario_despacha')::uuid,
        (p_argumentos ->> 'p_id_sucursal')::integer,
        p_argumentos ->> 'p_motivo'
      );
    when 'salida' then
      v_respuesta := public.registrar_salida_stock_trazable_atomico(
        p_argumentos ->> 'p_origen',
        (p_argumentos ->> 'p_id_colaborador')::integer,
        (p_argumentos ->> 'p_id_usuario')::uuid,
        (p_argumentos ->> 'p_id_producto')::integer,
        p_argumentos ->> 'p_talla',
        (p_argumentos ->> 'p_cantidad')::integer,
        (p_argumentos ->> 'p_id_sucursal')::integer,
        p_argumentos ->> 'p_tipo_salida'
      );
    when 'desvinculacion' then
      v_respuesta := public.desvincular_colaborador_trazable_atomico(
        (p_argumentos ->> 'p_id_colaborador')::integer,
        (p_argumentos ->> 'p_id_usuario')::uuid,
        p_argumentos ->> 'p_accion_dotacion'
      );
    when 'solicitud_anulacion' then
      v_respuesta := public.solicitar_anulacion_factura_atomica(
        (p_argumentos ->> 'p_id_factura')::integer,
        (p_argumentos ->> 'p_id_usuario_solicita')::uuid,
        p_argumentos ->> 'p_motivo'
      );
    when 'resolver_anulacion' then
      v_respuesta := public.resolver_anulacion_factura_atomica(
        (p_argumentos ->> 'p_id_solicitud')::integer,
        p_argumentos ->> 'p_estado',
        p_argumentos ->> 'p_observacion_resolucion',
        (p_argumentos ->> 'p_id_usuario_resuelve')::uuid
      );
    when 'transferencia_stock' then
      v_respuesta := public.crear_solicitud_transferencia_stock_atomica(
        (p_argumentos ->> 'p_id_sucursal_origen')::integer,
        (p_argumentos ->> 'p_id_sucursal_destino')::integer,
        (p_argumentos ->> 'p_id_producto')::integer,
        p_argumentos ->> 'p_talla',
        (p_argumentos ->> 'p_cantidad')::integer,
        p_argumentos ->> 'p_motivo',
        (p_argumentos ->> 'p_id_usuario')::uuid
      );
    when 'transferencia_colaborador' then
      v_respuesta := public.crear_solicitud_transferencia_colaborador_atomica(
        (p_argumentos ->> 'p_id_colaborador')::integer,
        (p_argumentos ->> 'p_id_sucursal_origen')::integer,
        (p_argumentos ->> 'p_id_sucursal_destino')::integer,
        p_argumentos ->> 'p_motivo',
        (p_argumentos ->> 'p_id_usuario')::uuid
      );
    when 'resolver_transferencia' then
      v_respuesta := public.resolver_transferencia_atomica(
        p_argumentos ->> 'p_tipo',
        (p_argumentos ->> 'p_id_solicitud')::bigint,
        p_argumentos ->> 'p_estado',
        p_argumentos ->> 'p_observacion_resolucion',
        (p_argumentos ->> 'p_id_usuario')::uuid
      );
    when 'crear_lotes_transferencia' then
      v_respuesta := public.crear_lotes_transferencia_atomico(
        (p_argumentos ->> 'p_id_sucursal_origen')::integer,
        p_argumentos -> 'p_ids_sucursales_destino',
        (p_argumentos ->> 'p_id_usuario_envia')::uuid,
        p_argumentos ->> 'p_motivo',
        p_argumentos -> 'p_items'
      );
    when 'resolver_lote_transferencia' then
      v_respuesta := public.resolver_lote_transferencia_atomico(
        (p_argumentos ->> 'p_id_lote')::bigint,
        p_argumentos ->> 'p_estado',
        (p_argumentos ->> 'p_id_usuario')::uuid,
        p_argumentos ->> 'p_observacion_resolucion'
      );
    else
      raise exception using
        errcode = 'P0001',
        message = 'La operación no está habilitada para idempotencia.';
  end case;

  update public.api_idempotency_request
  set respuesta = v_respuesta
  where idempotency_key = p_idempotency_key;

  return v_respuesta;
end;
$function$;

revoke all on function public.ejecutar_operacion_idempotente(uuid, uuid, text, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.ejecutar_operacion_idempotente(uuid, uuid, text, text, jsonb)
  to service_role;
