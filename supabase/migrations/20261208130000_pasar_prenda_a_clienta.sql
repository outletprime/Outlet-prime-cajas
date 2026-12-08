-- Pasar una prenda apartada (sin pagar) a otra clienta, la que elija quien acomoda.
-- Solo Dueñas y Operación live. Queda anotado quién la movió, de quién a quién.

create or replace function public.puede_pasar_prenda() returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from equipo where usuario_id = auth.uid() and rol in ('duena', 'live'))
$$;

-- Lo que se muestra antes de pasarla: la clave, de quién es y quiénes la esperan (en su orden)
create or replace function public.live_pasar_info(p_apartado uuid) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare
  a live_apartados;
  c live_cuentas;
begin
  if not puede_pasar_prenda() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  select * into a from live_apartados where id = p_apartado;
  if not found or a.estado <> 'apartada' then raise exception 'Esa prenda ya no está apartada (o ya se pagó).'; end if;
  if a.prenda is null then raise exception 'Esta prenda no se puede pasar a otra clienta desde aquí.'; end if;
  select * into c from live_cuentas where id = a.cuenta_id;
  return jsonb_build_object(
    'clave', live_num(a.prenda),
    'clienta_id', a.clienta_id,
    'clienta', (select trim(nombre || coalesce(' ' || apellidos, '')) from clientas where id = a.clienta_id),
    'nota_enviada', c.cobro_enviado_en is not null,
    'espera', coalesce((select jsonb_agg(jsonb_build_object('id', cl.id,
                                 'nombre', trim(cl.nombre || coalesce(' ' || cl.apellidos, '')), 'usuario', cl.tiktok)
                               order by e.mensaje_en, e.creado_en)
                          from live_apartados e join clientas cl on cl.id = e.clienta_id
                         where e.prenda = a.prenda and e.estado = 'espera'), '[]'::jsonb));
end $$;

-- Buscar a cualquier clienta por nombre, usuario o teléfono (para elegir a quién se le pasa)
create or replace function public.live_pasar_buscar(p_texto text) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare
  v_t text := trim(coalesce(p_texto, ''));
  v_dig text := regexp_replace(coalesce(p_texto, ''), '\D', '', 'g');
begin
  if not puede_pasar_prenda() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  if length(v_t) < 2 then return '[]'::jsonb; end if;
  v_t := replace(replace(replace(ltrim(v_t, '@'), '\', '\\'), '%', '\%'), '_', '\_');
  return coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'nombre', x.nom, 'usuario', x.tiktok) order by x.nom)
    from (select cl.id, trim(cl.nombre || coalesce(' ' || cl.apellidos, '')) nom, cl.tiktok
            from clientas cl
           where trim(cl.nombre || coalesce(' ' || cl.apellidos, '')) ilike '%' || v_t || '%'
              or cl.tiktok ilike '%' || v_t || '%'
              or (length(v_dig) >= 4 and regexp_replace(coalesce(cl.telefono, ''), '\D', '', 'g') like '%' || v_dig)
           order by 2 limit 12) x), '[]'::jsonb);
end $$;

create or replace function public.live_pasar_a_clienta(p_apartado uuid, p_clienta uuid, p_por text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  a live_apartados;
  e live_apartados;
  c live_cuentas;
  k live_cuentas;
  v_cfg live_config;
  v_dest clientas;
  v_por text := coalesce(nullif(trim(p_por), ''), (select email from equipo where usuario_id = auth.uid()));
  v_de text;
  v_a text;
  v_clave text;
  v_activo boolean;
  v_txt text;
  v_nota boolean;
begin
  if not puede_pasar_prenda() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  select * into a from live_apartados where id = p_apartado for update;
  if not found or a.estado <> 'apartada' then raise exception 'Esa prenda ya no está apartada (o ya se pagó).'; end if;
  if a.prenda is null then raise exception 'Esta prenda no se puede pasar a otra clienta desde aquí.'; end if;
  if a.clienta_id = p_clienta then raise exception 'Esa prenda ya es de esa clienta.'; end if;
  select * into v_dest from clientas where id = p_clienta;
  if not found then raise exception 'No existe esa clienta.'; end if;
  perform 1 from prendas where numero = a.prenda for update;

  v_clave := live_num(a.prenda);
  select trim(nombre || coalesce(' ' || apellidos, '')) into v_de from clientas where id = a.clienta_id;
  v_a := trim(v_dest.nombre || coalesce(' ' || v_dest.apellidos, ''));

  -- Se le quita a quien la tenía (sin ofrecerla a la lista de espera: va directo a la clienta elegida)
  update live_apartados set estado = 'liberada', actualizado_en = now(),
         liberada_por = v_por, liberada_motivo = 'pasada a ' || v_a
   where id = a.id;
  perform live_recalcular(a.cuenta_id);
  select * into c from live_cuentas where id = a.cuenta_id;
  v_nota := c.cobro_enviado_en is not null and c.estado in ('por_pagar', 'pago_incompleto');
  if c.piezas = 0 and c.estado in ('por_pagar', 'pago_incompleto') then
    update live_cuentas set estado = 'cancelada' where id = c.id;
    v_nota := false;
  end if;

  -- Se le da a la clienta elegida (si estaba en espera de esa prenda, se usa ese mismo lugar)
  select * into e from live_apartados where prenda = a.prenda and clienta_id = p_clienta and estado = 'espera' for update;
  if found then
    k := live_cuenta_para(e.live_id, p_clienta);
    update live_apartados set estado = 'apartada', cuenta_id = k.id, actualizado_en = now() where id = e.id;
  else
    k := live_cuenta_para(a.live_id, p_clienta);
    insert into live_apartados (live_id, prenda, clienta_id, cuenta_id, estado, precio, mensaje_en, origen, origen_usuario)
    values (a.live_id, a.prenda, p_clienta, k.id, 'apartada', a.precio, now(), 'manual', v_por);
  end if;
  perform live_recalcular(k.id);
  select * into k from live_cuentas where id = k.id;

  -- Aviso a la clienta nueva, igual que cuando le toca por lista de espera
  select * into v_cfg from live_config limit 1;
  select estado = 'activo' into v_activo from lives where id = k.live_id;
  if v_activo or k.estado = 'abierta' then
    v_txt := format('🎉 ¡La %s ahora es tuya! Al terminar el live te mandamos tu total.', v_clave);
  else
    update live_cuentas set
      clabe = coalesce(clabe, nullif(trim(v_cfg.clabe), '')),
      cobro_enviado_en = now(),
      recordatorio_en = now() + v_cfg.horas_recordatorio * interval '1 hour',
      recordado_en = null,
      limite_pago = now() + v_cfg.horas_limite * interval '1 hour',
      liberar_en = now() + v_cfg.horas_liberar * interval '1 hour'
    where id = k.id;
    v_txt := format('🎉 ¡La %s ahora es tuya!', v_clave) || E'\n' || live_texto_cobro(k.id);
  end if;
  perform wa_encolar(v_dest.telefono, v_txt, p_clienta);

  perform avisos_encolar('acomodo', 'pasada:' || a.id,
    format('🔁 %s: de %s a %s', v_clave, v_de, v_a),
    format('Llévala al casillero %s. La pasó %s.', coalesce(k.casillero, '⚠️ sin casillero libre'), split_part(coalesce(v_por, 'acomodo'), '@', 1)),
    'live.html#acomodo');
  insert into bitacora (usuario_id, usuario, accion, detalle)
  values (auth.uid(), v_por, 'prenda pasada a otra clienta', jsonb_build_object('clave', v_clave, 'de', v_de, 'a', v_a, 'casillero', k.casillero));

  return jsonb_build_object('clave', v_clave, 'de', v_de, 'a', v_a, 'casillero', k.casillero, 'nota_original', v_nota);
end $$;

revoke all on function public.puede_pasar_prenda(), public.live_pasar_info(uuid), public.live_pasar_buscar(text), public.live_pasar_a_clienta(uuid, uuid, text) from public, anon;
grant execute on function public.puede_pasar_prenda(), public.live_pasar_info(uuid), public.live_pasar_buscar(text), public.live_pasar_a_clienta(uuid, uuid, text) to authenticated;
