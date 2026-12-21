-- =====================================================================
-- Subasta en el live (para la app VIP)
--
-- - La host elige el modo del live: precio fijo o subasta.
-- - En subasta abre una prenda (por su clave); parte de $9 y cada puja sube $10.
-- - Las clientas pujan desde la app; la app muestra el precio de la puja que va ganando.
-- - La host la cierra ("Vendida"): la prenda queda apartada a la ganadora al precio de su puja.
-- - Mientras está en subasta la prenda queda reservada: quien la pida por comentario queda en espera.
--
-- Solo agrega. Cambia dos funciones existentes únicamente para que NO toquen los precios
-- fijos (app y subasta): live_precio y live_volumen_aplicar.
-- =====================================================================

alter table public.live_apartados add column if not exists precio_fijo boolean not null default false;
alter table public.lives add column if not exists modo text not null default 'fijo';
alter table public.lives drop constraint if exists lives_modo_check;
alter table public.lives add constraint lives_modo_check check (modo in ('fijo', 'subasta'));
alter table public.live_config add column if not exists subasta_inicio numeric not null default 9;
alter table public.live_config add column if not exists subasta_paso numeric not null default 10;

create table if not exists public.live_subastas (
  id uuid primary key default gen_random_uuid(),
  live_id uuid not null references public.lives (id),
  prenda integer not null,
  estado text not null default 'abierta' check (estado in ('abierta', 'vendida', 'cancelada')),
  inicio numeric not null,
  paso numeric not null,
  precio_actual numeric,
  ganadora uuid references public.clientas (id),
  pujas integer not null default 0,
  ultima_puja_en timestamptz,
  abierta_en timestamptz not null default now(),
  abierta_por text,
  cerrada_en timestamptz,
  cerrada_por text,
  apartado_id uuid
);
create unique index if not exists live_subastas_una_abierta on public.live_subastas (live_id) where estado = 'abierta';
create table if not exists public.live_pujas (
  id bigint generated always as identity primary key,
  subasta_id uuid not null references public.live_subastas (id),
  clienta_id uuid not null references public.clientas (id),
  monto numeric not null,
  en timestamptz not null default now()
);
create index if not exists live_pujas_subasta on public.live_pujas (subasta_id, id);

alter table public.live_subastas enable row level security;
alter table public.live_pujas enable row level security;
drop policy if exists live_subastas_equipo on public.live_subastas;
create policy live_subastas_equipo on public.live_subastas for select to authenticated using (public.mi_rol() is not null);
drop policy if exists live_pujas_equipo on public.live_pujas;
create policy live_pujas_equipo on public.live_pujas for select to authenticated using (public.mi_rol() is not null);

-- Lo apartado por la app o por subasta lleva precio fijo: no lo mueven ni el precio del live ni el volumen
create or replace function public.live_apartado_precio_vip() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_cfg live_config;
  v_prenda numeric;
  v_live numeric;
begin
  if new.prenda is null or new.origen is null or new.origen not in ('app', 'subasta') then return new; end if;
  new.precio_fijo := true;
  if new.origen = 'subasta' then return new; end if;
  select * into v_cfg from live_config limit 1;
  select precio into v_prenda from prendas where numero = new.prenda;
  select precio into v_live from lives where id = new.live_id;
  if v_prenda is null or v_prenda in (coalesce(v_cfg.precio, 89), coalesce(v_live, 89), 89, 99) then
    new.precio := coalesce(v_cfg.precio_vip, 89);
  end if;
  return new;
end $$;

create or replace function public.live_precio(p_live uuid, p_precio numeric)
 returns numeric language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_normal numeric;
  v_cuenta uuid;
begin
  if not puede_operar() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  if p_precio is null or not (p_precio = any (live_precios_validos())) then
    raise exception 'El precio del live solo puede ser $89 o $129.';
  end if;
  update lives set precio = p_precio where id = p_live and tipo = 'redes' and estado = 'activo';
  if not found then raise exception 'Ese live ya no está en curso.'; end if;

  select coalesce(precio, 89) into v_normal from live_config limit 1;
  update live_apartados a set precio = p_precio, actualizado_en = now()
   where a.live_id = p_live and a.estado in ('apartada', 'espera') and a.precio is distinct from p_precio
     and not a.precio_fijo
     and exists (select 1 from prendas p where p.numero = a.prenda and p.precio is not distinct from v_normal);

  for v_cuenta in select id from live_cuentas where live_id = p_live and estado = 'abierta' loop
    perform live_recalcular(v_cuenta);
    perform live_volumen_aplicar(v_cuenta);
  end loop;
  return p_precio;
end $function$;

create or replace function public.live_volumen_aplicar(p_cuenta uuid)
 returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  c live_cuentas;
  l lives;
  v_normal numeric;
  v_n integer;
  v_precio numeric;
  v_cambios integer;
begin
  if p_cuenta is null then return; end if;
  select * into c from live_cuentas where id = p_cuenta;
  if not found or c.cobro_enviado_en is not null or coalesce(c.monto_pagado, 0) > 0
     or c.estado not in ('abierta', 'por_pagar') then return; end if;
  select * into l from lives where id = c.live_id;
  if not found or l.tipo is distinct from 'redes' or l.volumen_autorizado_en is null then return; end if;

  select coalesce(precio, 89) into v_normal from live_config limit 1;
  select count(*) into v_n from live_apartados where cuenta_id = c.id and estado = 'apartada';
  v_precio := live_volumen_precio(v_n, coalesce(l.precio, v_normal, 89));

  update live_apartados a set precio = v_precio, actualizado_en = now()
   where a.cuenta_id = c.id and a.estado = 'apartada' and a.precio is distinct from v_precio
     and not a.precio_fijo
     and exists (select 1 from prendas p where p.numero = a.prenda and p.precio is not distinct from v_normal);
  get diagnostics v_cambios = row_count;
  if v_cambios > 0 then perform live_recalcular(c.id); end if;
end $function$;

-- ---------------------------------------------------------------------
-- Equipo / host
-- ---------------------------------------------------------------------
create or replace function public.subasta_puede() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(mi_rol() in ('duena', 'supervisor', 'operacion', 'live', 'host'), false)
$$;

create or replace function public.subasta_json(s public.live_subastas) returns jsonb language sql stable set search_path = public as $$
  select case when s.id is null then null else jsonb_build_object(
    'id', s.id, 'clave', live_num(s.prenda), 'estado', s.estado, 'inicio', s.inicio, 'paso', s.paso,
    'precio_actual', s.precio_actual, 'siguiente', coalesce(s.precio_actual + s.paso, s.inicio), 'pujas', s.pujas,
    'ganadora', (select trim(nombre || coalesce(' ' || apellidos, '')) from clientas where id = s.ganadora),
    'abierta_en', s.abierta_en, 'ultima_puja_en', s.ultima_puja_en) end
$$;

create or replace function public.live_modo(p_modo text) returns text
language plpgsql security definer set search_path = public as $$
declare l lives;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite cambiar el modo del live.'; end if;
  if p_modo not in ('fijo', 'subasta') then raise exception 'Modo no válido.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1 for update;
  if not found then raise exception 'No hay un live en curso.'; end if;
  if p_modo = 'fijo' and exists (select 1 from live_subastas where live_id = l.id and estado = 'abierta') then
    raise exception 'Primero cierra o cancela la subasta que está abierta.';
  end if;
  update lives set modo = p_modo where id = l.id;
  return p_modo;
end $$;

create or replace function public.subasta_estado() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare l lives; s live_subastas;
begin
  if mi_rol() is null then raise exception 'Sin acceso.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if not found then return jsonb_build_object('en_vivo', false); end if;
  select * into s from live_subastas where live_id = l.id and estado = 'abierta';
  return jsonb_build_object('en_vivo', true, 'modo', l.modo, 'subasta', subasta_json(s),
    'ultimas', coalesce((select jsonb_agg(x) from (
      select live_num(prenda) clave, estado, precio_actual, (select split_part(nombre, ' ', 1) from clientas where id = ganadora) ganadora
        from live_subastas where live_id = l.id and estado <> 'abierta' order by cerrada_en desc limit 8) x), '[]'::jsonb));
end $$;

create or replace function public.subasta_abrir(p_codigo text, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  l lives; v_cfg live_config; v_n integer := clave_a_num(p_codigo); v_pr prendas; s live_subastas;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite abrir subastas.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1 for update;
  if not found then raise exception 'No hay un live en curso.'; end if;
  if exists (select 1 from live_subastas where live_id = l.id and estado = 'abierta') then
    raise exception 'Ya hay una subasta abierta. Ciérrala antes de abrir otra.';
  end if;
  if v_n is null or not clave_valida(v_n) then raise exception 'Ese código no existe. Revísalo en la etiqueta.'; end if;
  perform prenda_asegurar(v_n);
  select * into v_pr from prendas where numero = v_n for update;
  if not found then raise exception 'Ese código no está registrado.'; end if;
  if v_pr.estado <> 'disponible' then raise exception 'La % ya no está disponible.', live_num(v_n); end if;
  select * into v_cfg from live_config limit 1;
  insert into live_subastas (live_id, prenda, inicio, paso, abierta_por)
  values (l.id, v_n, coalesce(v_cfg.subasta_inicio, 9), coalesce(v_cfg.subasta_paso, 10), p_usuario) returning * into s;
  -- Queda reservada: quien la pida por comentario entra a la lista de espera
  update prendas set estado = 'apartada', actualizada_en = now() where numero = v_n;
  update lives set modo = 'subasta' where id = l.id;
  return subasta_json(s);
end $$;

create or replace function public.subasta_cerrar(p_subasta uuid, p_vender boolean default true, p_usuario text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  s live_subastas; c live_cuentas; v_ap uuid;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite cerrar subastas.'; end if;
  select * into s from live_subastas where id = p_subasta for update;
  if not found or s.estado <> 'abierta' then raise exception 'Esa subasta ya se cerró.'; end if;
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
  -- El precio de la puja manda (otro disparador pone el precio del live al insertar)
  update live_apartados set precio = s.precio_actual where id = v_ap and precio is distinct from s.precio_actual;
  perform live_recalcular(c.id);
  update live_subastas set estado = 'vendida', cerrada_en = now(), cerrada_por = p_usuario, apartado_id = v_ap where id = s.id returning * into s;
  return subasta_json(s) || jsonb_build_object('casillero', (select coalesce(a.casillero, c.casillero) from live_apartados a where a.id = v_ap));
end $$;

-- ---------------------------------------------------------------------
-- Clienta (app)
-- ---------------------------------------------------------------------
create or replace function public.vip_subasta(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  l lives; s live_subastas; u live_subastas;
begin
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if not found then return jsonb_build_object('en_vivo', false, 'modo', 'fijo'); end if;
  select * into s from live_subastas where live_id = l.id and estado = 'abierta';
  select * into u from live_subastas where live_id = l.id and estado <> 'abierta' and cerrada_en > now() - interval '25 seconds' order by cerrada_en desc limit 1;
  return jsonb_build_object('en_vivo', true, 'modo', l.modo,
    'subasta', case when s.id is null then null else jsonb_build_object(
      'id', s.id, 'clave', live_num(s.prenda), 'precio_actual', s.precio_actual,
      'siguiente', coalesce(s.precio_actual + s.paso, s.inicio), 'pujas', s.pujas,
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
  if s.ganadora = v_cl then return jsonb_build_object('resultado', 'ya_ganas', 'precio_actual', s.precio_actual); end if;
  v_sig := coalesce(s.precio_actual + s.paso, s.inicio);
  -- Alguien pujó antes: el monto que vio la clienta ya no es el siguiente
  if p_monto is distinct from v_sig then return jsonb_build_object('resultado', 'cambio', 'precio_actual', s.precio_actual, 'siguiente', v_sig); end if;
  insert into live_pujas (subasta_id, clienta_id, monto) values (s.id, v_cl, v_sig);
  update live_subastas set precio_actual = v_sig, ganadora = v_cl, pujas = pujas + 1, ultima_puja_en = now() where id = s.id;
  return jsonb_build_object('resultado', 'ganas', 'precio_actual', v_sig, 'siguiente', v_sig + s.paso);
end $$;

revoke all on function public.subasta_json(public.live_subastas) from public, anon;
revoke all on function public.live_modo(text), public.subasta_estado(), public.subasta_abrir(text, text), public.subasta_cerrar(uuid, boolean, text), public.subasta_puede() from public, anon;
grant execute on function public.live_modo(text), public.subasta_estado(), public.subasta_abrir(text, text), public.subasta_cerrar(uuid, boolean, text), public.subasta_puede() to authenticated;
grant execute on function public.vip_subasta(text), public.vip_pujar(text, uuid, numeric) to anon, authenticated;
