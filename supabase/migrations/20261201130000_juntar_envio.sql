-- Juntar en un solo envío: cuando una clienta tiene pedidos repartidos en varias cajas (o salidas) y todo
-- cabe en un solo paquete, los pedidos elegidos pasan a una sola salida para hacer UNA guía.
-- La caja (o salida) que se queda sin pedidos se libera sola. Lo hacen solo Dueña y Operación live.
-- No toca cobros ni importes: solo cambia en qué envío va cada pedido.

create or replace function public.caja_juntar(p_destino uuid, p_pedidos uuid[], p_usuario text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  d asignaciones;
  o asignaciones;
  v_por text := coalesce(nullif(trim(p_usuario), ''), (select email from equipo where usuario_id = auth.uid()));
  v_origenes uuid[];
  v_liberadas text[] := '{}';
  v_de text[] := '{}';
  v_ped integer;
  v_pren integer;
  v_falta text;
  v_cl text;
begin
  if not exists (select 1 from equipo where usuario_id = auth.uid() and rol in ('duena', 'live')) then
    raise exception 'Solo una Dueña u Operación live puede juntar envíos.';
  end if;
  if coalesce(array_length(p_pedidos, 1), 0) = 0 then raise exception 'Elige al menos un pedido para juntar.'; end if;

  select * into d from asignaciones where id = p_destino for update;
  if not found or d.estado = 'enviada' then raise exception 'Ese envío ya salió o cambió. Revisa de nuevo.'; end if;
  if d.guia_pegada_en is not null or d.guia_impresa_en is not null
     or exists (select 1 from envios_skydrop e where e.asignacion_id = d.id and e.estado in ('comprando', 'comprada')) then
    raise exception 'Este envío ya tiene guía: ya no se le pueden juntar más pedidos. Una Dueña debe cancelar la guía primero.';
  end if;

  select array_agg(distinct p.asignacion_id), count(*), coalesce(sum(p.prendas), 0)
    into v_origenes, v_ped, v_pren
    from pedidos p where p.id = any(p_pedidos) and p.asignacion_id <> d.id;
  if v_ped = 0 then raise exception 'Esos pedidos ya están en este envío.'; end if;
  if v_ped <> (select count(distinct x) from unnest(p_pedidos) x) then
    raise exception 'Algún pedido cambió mientras tanto. Revisa de nuevo.';
  end if;

  for o in select * from asignaciones where id = any(v_origenes) order by id for update loop
    if o.clienta_id <> d.clienta_id then raise exception 'Solo se pueden juntar pedidos de la misma clienta.'; end if;
    if o.estado = 'enviada' then raise exception 'Lo de la caja % ya se envió.', o.caja; end if;
    if o.guia_pegada_en is not null or o.guia_impresa_en is not null
       or exists (select 1 from envios_skydrop e where e.asignacion_id = o.id and e.estado in ('comprando', 'comprada')) then
      raise exception 'Lo de la caja % ya tiene guía: una Dueña debe cancelarla antes de juntarlo.', o.caja;
    end if;
    v_de := v_de || o.caja;
  end loop;

  -- Si el destino ya salió de su caja, lo que se junta debe poder salir también
  if d.estado <> 'activa' then
    if exists (select 1 from ventas_privadas v where v.pedido_id = any(p_pedidos) and v.estado = 'por_cobrar') then
      raise exception 'POR_COBRAR: uno de los pedidos es una venta privada sin pagar. Regístrale el pago antes de juntarlo.' using errcode = 'P0001';
    end if;
    select string_agg(live_folio(c.folio), ', ' order by c.folio) into v_falta
      from live_cuentas c
     where c.pedido_id = any(p_pedidos) and c.estado = 'pagada' and c.en_caja_en is null;
    if v_falta is not null then
      raise exception 'Todavía falta pasar a la caja: %. Márcalo con "Ya está en la caja" en el panel del live → Casilleros.', v_falta;
    end if;
  end if;

  update pedidos set asignacion_id = d.id, caja = d.caja where id = any(p_pedidos);
  update live_cuentas set asignacion_id = d.id, caja = d.caja where pedido_id = any(p_pedidos);
  update ventas_privadas set caja = d.caja where pedido_id = any(p_pedidos);

  -- Cambió el contenido: las cotizaciones anteriores ya no sirven (peso y valor asegurado)
  delete from envios_skydrop where asignacion_id = d.id and estado = 'cotizada';
  delete from envios_skydrop where asignacion_id = any(v_origenes) and estado = 'cotizada';

  -- La caja o salida que se quedó sin pedidos se libera
  for o in select * from asignaciones a where a.id = any(v_origenes)
              and not exists (select 1 from pedidos p where p.asignacion_id = a.id) loop
    if o.estado = 'activa' then v_liberadas := v_liberadas || o.caja; end if;
    delete from asignaciones where id = o.id;
  end loop;

  update asignaciones
     set movimientos = coalesce(movimientos, '[]'::jsonb) || jsonb_build_object(
           'tipo', 'juntar', 'de', array_to_string(v_de, ', '), 'a', d.caja, 'pedidos', v_ped, 'prendas', v_pren,
           'fecha', now(), 'por', v_por)
   where id = d.id;

  select trim(nombre || coalesce(' ' || apellidos, '')) into v_cl from clientas where id = d.clienta_id;
  perform bitacora_anotar('juntar_envio', jsonb_build_object(
    'clienta', v_cl, 'destino', d.id, 'caja_destino', d.caja, 'de_cajas', to_jsonb(v_de),
    'pedidos', to_jsonb(p_pedidos), 'prendas', v_pren, 'cajas_liberadas', to_jsonb(v_liberadas), 'por', v_por));

  return jsonb_build_object('destino', d.id, 'caja', d.caja, 'de', to_jsonb(v_de), 'liberadas', to_jsonb(v_liberadas),
                            'pedidos', v_ped, 'prendas', v_pren, 'clienta', v_cl);
end $$;

revoke all on function public.caja_juntar(uuid, uuid[], text) from public, anon;
grant execute on function public.caja_juntar(uuid, uuid[], text) to authenticated;
