-- =====================================================================
-- Subasta con reloj: dura 35 segundos desde que la host la abre.
-- Al terminar se cierra sola al último precio pujado (si nadie pujó, se cancela
-- y la prenda vuelve a estar disponible). No hay tarea programada: la cierra la
-- primera consulta que llegue después de la hora (la app y la pantalla de la host
-- consultan cada segundo), y ninguna puja entra después de la hora.
-- =====================================================================

alter table public.live_config add column if not exists subasta_segundos integer not null default 35;
alter table public.live_subastas add column if not exists termina_en timestamptz;

-- Cierre interno (sin revisar rol): lo usan el reloj y el botón de la host
create or replace function public.subasta_finalizar(p_subasta uuid, p_vender boolean, p_usuario text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s live_subastas; c live_cuentas; v_ap uuid;
begin
  select * into s from live_subastas where id = p_subasta for update;
  if not found or s.estado <> 'abierta' then return null; end if;
  perform 1 from prendas where numero = s.prenda for update;

  if not p_vender or s.ganadora is null then
    update live_subastas set estado = 'cancelada', cerrada_en = now(), cerrada_por = p_usuario where id = s.id returning * into s;
    update prendas set estado = 'disponible', actualizada_en = now() where numero = s.prenda;
    perform live_ofrecer_espera(s.prenda);
    return subasta_json(s);
  end if;

  c := live_cuenta_para(s.live_id, s.ganadora);
  update live_apartados set estado = 'cancelada', actualizado_en = now()
   where prenda = s.prenda and clienta_id = s.ganadora and estado = 'espera';
  insert into live_apartados (live_id, prenda, clienta_id, cuenta_id, estado, precio, mensaje_en, origen, origen_usuario, precio_fijo)
  values (s.live_id, s.prenda, s.ganadora, c.id, 'apartada', s.precio_actual, s.ultima_puja_en, 'subasta', null, true)
  returning id into v_ap;
  update live_apartados set precio = s.precio_actual where id = v_ap and precio is distinct from s.precio_actual;
  perform live_recalcular(c.id);
  update live_subastas set estado = 'vendida', cerrada_en = now(), cerrada_por = p_usuario, apartado_id = v_ap where id = s.id returning * into s;
  return subasta_json(s) || jsonb_build_object('casillero', (select coalesce(a.casillero, c.casillero) from live_apartados a where a.id = v_ap));
end $$;

-- Cierra la subasta del live si ya se le acabó el tiempo
create or replace function public.subasta_vencer(p_live uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  select id into v_id from live_subastas where live_id = p_live and estado = 'abierta' and termina_en is not null and termina_en <= clock_timestamp();
  if v_id is not null then perform subasta_finalizar(v_id, true, 'reloj'); end if;
end $$;

create or replace function public.subasta_json(s public.live_subastas) returns jsonb language sql stable set search_path = public as $$
  select case when s.id is null then null else jsonb_build_object(
    'id', s.id, 'clave', live_num(s.prenda), 'estado', s.estado, 'inicio', s.inicio, 'paso', s.paso,
    'precio_actual', s.precio_actual, 'siguiente', coalesce(s.precio_actual + s.paso, s.inicio), 'pujas', s.pujas,
    'ganadora', (select trim(nombre || coalesce(' ' || apellidos, '')) from clientas where id = s.ganadora),
    'segundos', greatest(0, extract(epoch from s.termina_en - clock_timestamp())),
    'abierta_en', s.abierta_en, 'ultima_puja_en', s.ultima_puja_en) end
$$;

create or replace function public.subasta_cerrar(p_subasta uuid, p_vender boolean default true, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite cerrar subastas.'; end if;
  r := subasta_finalizar(p_subasta, p_vender, p_usuario);
  if r is null then raise exception 'Esa subasta ya se cerró.'; end if;
  return r;
end $$;

create or replace function public.subasta_abrir(p_codigo text, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  l lives; v_cfg live_config; v_n integer := clave_a_num(p_codigo); v_pr prendas; s live_subastas;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite abrir subastas.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1 for update;
  if not found then raise exception 'No hay un live en curso.'; end if;
  perform subasta_vencer(l.id);
  if exists (select 1 from live_subastas where live_id = l.id and estado = 'abierta') then
    raise exception 'Ya hay una subasta abierta. Espera a que termine el reloj.';
  end if;
  if v_n is null or not clave_valida(v_n) then raise exception 'Ese código no existe. Revísalo en la etiqueta.'; end if;
  perform prenda_asegurar(v_n);
  select * into v_pr from prendas where numero = v_n for update;
  if not found then raise exception 'Ese código no está registrado.'; end if;
  if v_pr.estado <> 'disponible' then raise exception 'La % ya no está disponible.', live_num(v_n); end if;
  select * into v_cfg from live_config limit 1;
  insert into live_subastas (live_id, prenda, inicio, paso, abierta_por, termina_en)
  values (l.id, v_n, coalesce(v_cfg.subasta_inicio, 9), coalesce(v_cfg.subasta_paso, 10), p_usuario,
          now() + make_interval(secs => coalesce(v_cfg.subasta_segundos, 35))) returning * into s;
  update prendas set estado = 'apartada', actualizada_en = now() where numero = v_n;
  update lives set modo = 'subasta' where id = l.id;
  return subasta_json(s);
end $$;

drop function if exists public.subasta_estado();
create function public.subasta_estado() returns jsonb
language plpgsql security definer set search_path = public as $$
declare l lives; s live_subastas;
begin
  if mi_rol() is null then raise exception 'Sin acceso.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if not found then return jsonb_build_object('en_vivo', false); end if;
  perform subasta_vencer(l.id);
  select * into s from live_subastas where live_id = l.id and estado = 'abierta';
  return jsonb_build_object('en_vivo', true, 'modo', l.modo, 'subasta', subasta_json(s),
    'ultimas', coalesce((select jsonb_agg(x) from (
      select live_num(prenda) clave, estado, precio_actual, (select split_part(nombre, ' ', 1) from clientas where id = ganadora) ganadora
        from live_subastas where live_id = l.id and estado <> 'abierta' order by cerrada_en desc limit 8) x), '[]'::jsonb));
end $$;

create or replace function public.vip_subasta(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  l lives; s live_subastas; u live_subastas;
begin
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if not found then return jsonb_build_object('en_vivo', false, 'modo', 'fijo'); end if;
  perform subasta_vencer(l.id);
  select * into s from live_subastas where live_id = l.id and estado = 'abierta';
  select * into u from live_subastas where live_id = l.id and estado <> 'abierta' and cerrada_en > now() - interval '25 seconds' order by cerrada_en desc limit 1;
  return jsonb_build_object('en_vivo', true, 'modo', l.modo,
    'subasta', case when s.id is null then null else jsonb_build_object(
      'id', s.id, 'clave', live_num(s.prenda), 'precio_actual', s.precio_actual,
      'siguiente', coalesce(s.precio_actual + s.paso, s.inicio), 'pujas', s.pujas,
      'segundos', greatest(0, extract(epoch from s.termina_en - clock_timestamp())),
      'vas_ganando', s.ganadora = v_cl, 'participas', exists (select 1 from live_pujas p where p.subasta_id = s.id and p.clienta_id = v_cl)) end,
    'ultima', case when u.id is null then null else jsonb_build_object(
      'clave', live_num(u.prenda), 'estado', u.estado, 'precio', u.precio_actual, 'ganaste', u.estado = 'vendida' and u.ganadora = v_cl) end);
end $$;

create or replace function public.vip_pujar(p_sesion text, p_subasta uuid, p_monto numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  s live_subastas; v_sig numeric;
begin
  select * into s from live_subastas where id = p_subasta for update;
  if not found or s.estado <> 'abierta' then return jsonb_build_object('resultado', 'cerrada'); end if;
  -- Se acabó el reloj: ya no entra ninguna puja
  if s.termina_en is not null and s.termina_en <= clock_timestamp() then
    perform subasta_finalizar(s.id, true, 'reloj');
    return jsonb_build_object('resultado', 'cerrada');
  end if;
  if s.ganadora = v_cl then return jsonb_build_object('resultado', 'ya_ganas', 'precio_actual', s.precio_actual); end if;
  v_sig := coalesce(s.precio_actual + s.paso, s.inicio);
  if p_monto is distinct from v_sig then return jsonb_build_object('resultado', 'cambio', 'precio_actual', s.precio_actual, 'siguiente', v_sig); end if;
  insert into live_pujas (subasta_id, clienta_id, monto) values (s.id, v_cl, v_sig);
  update live_subastas set precio_actual = v_sig, ganadora = v_cl, pujas = pujas + 1, ultima_puja_en = now() where id = s.id;
  return jsonb_build_object('resultado', 'ganas', 'precio_actual', v_sig, 'siguiente', v_sig + s.paso);
end $$;

revoke all on function public.subasta_finalizar(uuid, boolean, text), public.subasta_vencer(uuid) from public, anon, authenticated;
revoke all on function public.subasta_estado() from public, anon;
grant execute on function public.subasta_estado() to authenticated;
