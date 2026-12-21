-- =====================================================================
-- Outlet Prime VIP · app para clientas (vip.html)
--
-- - La clienta entra con un enlace de invitación, elige un código de 6 dígitos y
--   después entra con su teléfono + código. No tiene usuario de Supabase: la app solo
--   puede llamar a las funciones vip_* y cada una ve únicamente lo de esa clienta.
-- - En el live escribe la clave de la prenda y toca "¡Lo quiero!": entra por el mismo
--   camino que un comentario (live_apartar), con origen 'app' y precio VIP.
-- - Puede ceder una prenda apartada SOLO si otra clienta está en espera de ella.
-- - Puede pedir su envío: se avisa al equipo, que cotiza como siempre.
--
-- Solo agrega; no borra ni cambia datos existentes.
-- =====================================================================

alter table public.live_config add column if not exists precio_vip numeric not null default 89;

create table if not exists public.vip_accesos (
  clienta_id uuid primary key references public.clientas (id),
  token text not null unique,
  pin_hash text,
  invitada_en timestamptz not null default now(),
  invitada_por text,
  activada_en timestamptz,
  ultimo_acceso timestamptz,
  fallos integer not null default 0,
  bloqueada_hasta timestamptz,
  activa boolean not null default true
);
create table if not exists public.vip_sesiones (
  token_hash text primary key,
  clienta_id uuid not null references public.clientas (id),
  creada_en timestamptz not null default now(),
  ultimo_uso timestamptz not null default now(),
  expira_en timestamptz not null default now() + interval '90 days'
);
create index if not exists vip_sesiones_clienta on public.vip_sesiones (clienta_id);
create table if not exists public.vip_fallos (ip text not null, en timestamptz not null default now());
create index if not exists vip_fallos_ip on public.vip_fallos (ip, en);
create table if not exists public.vip_envios (
  id uuid primary key default gen_random_uuid(),
  clienta_id uuid not null references public.clientas (id),
  asignacion_id uuid,
  estado text not null default 'pedida' check (estado in ('pedida', 'atendida', 'cancelada')),
  pedida_en timestamptz not null default now(),
  atendida_en timestamptz,
  atendida_por text
);
create index if not exists vip_envios_clienta on public.vip_envios (clienta_id, pedida_en desc);

alter table public.vip_accesos enable row level security;
alter table public.vip_sesiones enable row level security;
alter table public.vip_fallos enable row level security;
alter table public.vip_envios enable row level security;
-- El equipo puede ver las solicitudes de envío; lo demás solo se toca por funciones.
drop policy if exists vip_envios_equipo on public.vip_envios;
create policy vip_envios_equipo on public.vip_envios for select to authenticated using (public.mi_rol() is not null);

-- ---------------------------------------------------------------------
-- Precio VIP: lo apartado desde la app vale precio_vip (si la prenda es de precio normal)
-- ---------------------------------------------------------------------
create or replace function public.live_apartado_precio_vip() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_cfg live_config;
  v_prenda numeric;
  v_live numeric;
begin
  if new.origen is distinct from 'app' or new.prenda is null then return new; end if;
  select * into v_cfg from live_config limit 1;
  select precio into v_prenda from prendas where numero = new.prenda;
  select precio into v_live from lives where id = new.live_id;
  if v_prenda is null or v_prenda in (coalesce(v_cfg.precio, 89), coalesce(v_live, 89), 89, 99) then
    new.precio := coalesce(v_cfg.precio_vip, 89);
  end if;
  return new;
end $$;
-- Corre después de live_apartado_precio (los disparadores van por orden alfabético)
drop trigger if exists live_apartado_precio_vip on public.live_apartados;
create trigger live_apartado_precio_vip before insert on public.live_apartados
  for each row execute function public.live_apartado_precio_vip();

-- ---------------------------------------------------------------------
-- Utilidades internas
-- ---------------------------------------------------------------------
create or replace function public.vip_ip() returns text language sql stable set search_path = public as $$
  select coalesce(nullif(trim(split_part(coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'x-forwarded-for', ''), ',', 1)), ''), 'sin-ip')
$$;

create or replace function public.vip_pin_valido(p text) returns boolean language sql immutable as $$
  select p ~ '^[0-9]{6}$'
     and p !~ '^(.)\1{5}$'
     and p not in ('123456', '654321', '012345', '123123', '112233', '121212')
$$;

create or replace function public.vip_abrir_sesion(p_clienta uuid) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v text := encode(gen_random_bytes(24), 'hex');
begin
  insert into vip_sesiones (token_hash, clienta_id) values (encode(digest(v, 'sha256'), 'hex'), p_clienta);
  delete from vip_sesiones where expira_en < now();
  update vip_accesos set ultimo_acceso = now(), fallos = 0, bloqueada_hasta = null where clienta_id = p_clienta;
  return v;
end $$;

-- Devuelve la clienta de una sesión viva (o error)
create or replace function public.vip_clienta(p_sesion text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare v uuid;
begin
  if length(coalesce(p_sesion, '')) < 32 then raise exception 'SESION'; end if;
  update vip_sesiones s set ultimo_uso = now()
   where s.token_hash = encode(digest(p_sesion, 'sha256'), 'hex') and s.expira_en > now()
     and exists (select 1 from vip_accesos a where a.clienta_id = s.clienta_id and a.activa)
  returning s.clienta_id into v;
  if v is null then raise exception 'SESION'; end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- Equipo: invitar a una clienta (o volver a invitarla para que elija código nuevo)
-- ---------------------------------------------------------------------
create or replace function public.vip_invitar(p_clienta uuid, p_reiniciar boolean default false, p_usuario text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  c clientas;
  a vip_accesos;
begin
  if mi_rol() is null or mi_rol() not in ('duena', 'supervisor', 'operacion', 'live') then
    raise exception 'Tu nivel de acceso no permite invitar a la app VIP.';
  end if;
  select * into c from clientas where id = p_clienta;
  if not found then raise exception 'No existe esa clienta.'; end if;
  if length(right(regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g'), 10)) <> 10 then
    raise exception 'La clienta necesita un teléfono de 10 dígitos para entrar a la app.';
  end if;
  select * into a from vip_accesos where clienta_id = p_clienta;
  if not found then
    insert into vip_accesos (clienta_id, token, invitada_por)
    values (p_clienta, encode(gen_random_bytes(16), 'hex'), p_usuario) returning * into a;
  elsif p_reiniciar or not a.activa then
    update vip_accesos set token = encode(gen_random_bytes(16), 'hex'), pin_hash = null, activada_en = null,
           fallos = 0, bloqueada_hasta = null, activa = true, invitada_en = now(), invitada_por = p_usuario
     where clienta_id = p_clienta returning * into a;
    delete from vip_sesiones where clienta_id = p_clienta;
  end if;
  return jsonb_build_object('token', a.token, 'activada', a.activada_en is not null,
    'nombre', trim(c.nombre || coalesce(' ' || c.apellidos, '')));
end $$;

create or replace function public.vip_quitar(p_clienta uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if mi_rol() is null or mi_rol() not in ('duena', 'supervisor') then raise exception 'Solo una Dueña o el Supervisor pueden quitar el acceso.'; end if;
  update vip_accesos set activa = false where clienta_id = p_clienta;
  delete from vip_sesiones where clienta_id = p_clienta;
end $$;

-- ---------------------------------------------------------------------
-- Clienta: invitación, elegir código y entrar
-- ---------------------------------------------------------------------
create or replace function public.vip_invitacion(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a vip_accesos;
begin
  if length(coalesce(p_token, '')) < 24 then return jsonb_build_object('valida', false); end if;
  select * into a from vip_accesos where token = p_token and activa;
  if not found then return jsonb_build_object('valida', false); end if;
  return jsonb_build_object('valida', true, 'activada', a.activada_en is not null,
    'nombre', (select split_part(nombre, ' ', 1) from clientas where id = a.clienta_id));
end $$;

create or replace function public.vip_activar(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a vip_accesos;
begin
  if length(coalesce(p_token, '')) < 24 then return jsonb_build_object('ok', false, 'motivo', 'invitacion'); end if;
  select * into a from vip_accesos where token = p_token and activa for update;
  if not found then return jsonb_build_object('ok', false, 'motivo', 'invitacion'); end if;
  if a.activada_en is not null then return jsonb_build_object('ok', false, 'motivo', 'ya_activada'); end if;
  if not vip_pin_valido(p_pin) then return jsonb_build_object('ok', false, 'motivo', 'codigo_debil'); end if;
  update vip_accesos set pin_hash = crypt(p_pin, gen_salt('bf', 10)), activada_en = now() where clienta_id = a.clienta_id;
  return jsonb_build_object('ok', true, 'sesion', vip_abrir_sesion(a.clienta_id),
    'nombre', (select split_part(nombre, ' ', 1) from clientas where id = a.clienta_id),
    'telefono', (select right(regexp_replace(telefono, '\D', '', 'g'), 10) from clientas where id = a.clienta_id));
end $$;

create or replace function public.vip_entrar(p_telefono text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_tel text := right(regexp_replace(coalesce(p_telefono, ''), '\D', '', 'g'), 10);
  v_ip text := vip_ip();
  a vip_accesos;
begin
  if length(v_tel) <> 10 or coalesce(p_pin, '') !~ '^[0-9]{6}$' then return jsonb_build_object('ok', false, 'motivo', 'datos'); end if;
  if (select count(*) from vip_fallos where ip = v_ip and en > now() - interval '10 minutes') >= 10 then
    return jsonb_build_object('ok', false, 'motivo', 'muchos');
  end if;
  select x.* into a from vip_accesos x join clientas c on c.id = x.clienta_id
   where x.activa and x.pin_hash is not null and right(regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g'), 10) = v_tel
   order by x.activada_en limit 1 for update of x;
  if found and a.bloqueada_hasta is not null and a.bloqueada_hasta > now() then
    return jsonb_build_object('ok', false, 'motivo', 'bloqueada', 'minutos', ceil(extract(epoch from a.bloqueada_hasta - now()) / 60));
  end if;
  if not found or a.pin_hash <> crypt(p_pin, a.pin_hash) then
    insert into vip_fallos (ip) values (v_ip);
    delete from vip_fallos where en < now() - interval '1 day';
    if found then
      update vip_accesos set fallos = fallos + 1,
             bloqueada_hasta = case when fallos + 1 >= 5 then now() + interval '15 minutes' else bloqueada_hasta end
       where clienta_id = a.clienta_id;
    end if;
    return jsonb_build_object('ok', false, 'motivo', 'no_coincide');
  end if;
  return jsonb_build_object('ok', true, 'sesion', vip_abrir_sesion(a.clienta_id),
    'nombre', (select split_part(nombre, ' ', 1) from clientas where id = a.clienta_id));
end $$;

create or replace function public.vip_salir(p_sesion text) returns void
language sql security definer set search_path = public, extensions as $$
  delete from vip_sesiones where token_hash = encode(digest(coalesce(p_sesion, ''), 'sha256'), 'hex')
$$;

-- ---------------------------------------------------------------------
-- Clienta: lo que ve en su app
-- ---------------------------------------------------------------------
create or replace function public.vip_estado(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  c clientas;
  v_live lives;
  v_cfg live_config;
begin
  select * into c from clientas where id = v_cl;
  select * into v_cfg from live_config limit 1;
  select * into v_live from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  return jsonb_build_object(
    'nombre', split_part(c.nombre, ' ', 1),
    'en_vivo', v_live.id is not null,
    'precio_vip', coalesce(v_cfg.precio_vip, 89),
    'precio_redes', coalesce(v_live.precio, v_cfg.precio, 89),
    'horas_pago', v_cfg.horas_limite,
    'carrito', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', a.id, 'clave', live_num(a.prenda), 'precio', a.precio, 'app', a.origen = 'app',
               'folio', k.folio, 'cuenta_estado', k.estado, 'limite_pago', k.limite_pago,
               'puede_ceder', exists (select 1 from live_apartados e where e.prenda = a.prenda and e.estado = 'espera' and e.clienta_id <> v_cl))
             order by a.creado_en desc)
        from live_apartados a join live_cuentas k on k.id = a.cuenta_id
       where a.clienta_id = v_cl and a.estado = 'apartada' and a.prenda is not null
         and k.estado in ('abierta', 'por_pagar', 'pago_incompleto')), '[]'::jsonb),
    'espera', coalesce((
      select jsonb_agg(jsonb_build_object('clave', live_num(e.prenda),
               'lugar', (select count(*) from live_apartados o where o.prenda = e.prenda and o.estado = 'espera'
                           and (coalesce(o.mensaje_en, o.creado_en), o.creado_en) <= (coalesce(e.mensaje_en, e.creado_en), e.creado_en)))
             order by e.creado_en desc)
        from live_apartados e where e.clienta_id = v_cl and e.estado = 'espera' and e.prenda is not null
         and not exists (select 1 from live_apartados v where v.prenda = e.prenda and v.estado = 'pagada')), '[]'::jsonb),
    'caja', (
      select jsonb_build_object('caja', s.caja, 'estado', s.estado,
               'prendas', (select count(*) from live_apartados a join live_cuentas k on k.id = a.cuenta_id
                            where k.asignacion_id = s.id and a.estado = 'pagada'),
               'lista', s.lista_guia_en is not null, 'guia', s.guia, 'paqueteria', s.paqueteria)
        from asignaciones s where s.clienta_id = v_cl and s.estado in ('activa', 'por_entregar')
       order by s.asignada_en desc limit 1),
    'envio', (select jsonb_build_object('estado', e.estado, 'pedida_en', e.pedida_en)
                from vip_envios e where e.clienta_id = v_cl and e.estado = 'pedida' order by e.pedida_en desc limit 1),
    'domicilio', case when coalesce(trim(c.calle), '') = '' then null else jsonb_build_object(
      'linea1', trim(c.calle || ' ' || coalesce(c.numero, '') || coalesce(' int. ' || nullif(trim(c.interior), ''), '')),
      'linea2', trim(coalesce(c.colonia, '') || ', ' || coalesce(c.ciudad, '') || ', ' || coalesce(c.estado, '') || ' · CP ' || coalesce(c.cp, ''))) end);
end $$;

-- "¡Lo quiero!": la clienta escribe la clave y entra por el mismo camino que un comentario
create or replace function public.vip_quiero(p_sesion text, p_codigo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  c clientas;
  v_live lives;
  v_n integer := clave_a_num(p_codigo);
  v_txt text := left(coalesce(p_codigo, ''), 40);
  r jsonb;
  v_res text;
begin
  if (select count(*) from live_comentarios where red = 'app' and clienta_id = v_cl and recibido_en > now() - interval '1 minute') >= 20 then
    return jsonb_build_object('resultado', 'despacio');
  end if;
  select * into v_live from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if not found then return jsonb_build_object('resultado', 'sin_live'); end if;
  if v_n is null or not clave_valida(v_n) then return jsonb_build_object('resultado', 'no_existe'); end if;
  select * into c from clientas where id = v_cl;

  r := live_apartar(v_live.id, v_cl, array[v_n], now(), 'app', null);
  v_res := case
    when r -> 'tuyas' @> to_jsonb(v_n) then 'tuya'
    when r -> 'ya' @> to_jsonb(v_n) then 'ya_tuya'
    when jsonb_array_length(r -> 'espera') > 0 then 'espera'
    when r -> 'limite' @> to_jsonb(v_n) then 'limite'
    when r -> 'vendidas' @> to_jsonb(v_n) then 'vendida'
    else 'no_existe' end;

  -- Queda guardado lo que escribió y a qué hora, igual que un comentario de redes
  insert into live_comentarios (live_id, red, usuario, nombre_visible, texto, comentado_en, recibido_en, prendas, interpretado_por, clienta_id, resultado, simulado)
  values (v_live.id, 'app', 'app:' || right(regexp_replace(coalesce(c.telefono, ''), '\D', '', 'g'), 4), split_part(c.nombre, ' ', 1),
          v_txt, now(), now(), array[v_n], 'app', v_cl, r || jsonb_build_object('resultado', v_res, 'red', 'app'), false);

  return jsonb_build_object('resultado', v_res, 'clave', live_num(v_n),
    'lugar', (r -> 'espera' -> 0 ->> 'pos')::int, 'casillero', r ->> 'casillero');
end $$;

-- Ceder una prenda: solo si otra clienta está en espera de ella
create or replace function public.vip_ceder(p_sesion text, p_apartado uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  a live_apartados;
begin
  select * into a from live_apartados where id = p_apartado and clienta_id = v_cl for update;
  if not found or a.estado <> 'apartada' or a.prenda is null then return jsonb_build_object('ok', false, 'motivo', 'no_apartada'); end if;
  if not exists (select 1 from live_apartados e where e.prenda = a.prenda and e.estado = 'espera' and e.clienta_id <> v_cl) then
    return jsonb_build_object('ok', false, 'motivo', 'sin_espera');
  end if;
  update live_apartados set liberada_por = 'clienta (app VIP)', liberada_motivo = 'La cedió desde la app a la siguiente en espera' where id = a.id;
  perform live_liberar_apartado(a.id);
  return jsonb_build_object('ok', true, 'clave', live_num(a.prenda));
end $$;

-- Pedir el envío de su caja: se avisa al equipo, que cotiza como siempre
create or replace function public.vip_pedir_envio(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_cl uuid := vip_clienta(p_sesion);
  c clientas;
  s asignaciones;
  v_id uuid;
begin
  select * into c from clientas where id = v_cl;
  select * into s from asignaciones where clienta_id = v_cl and estado in ('activa', 'por_entregar') order by asignada_en desc limit 1;
  if not found then return jsonb_build_object('ok', false, 'motivo', 'sin_caja'); end if;
  if exists (select 1 from vip_envios where clienta_id = v_cl and estado = 'pedida') then return jsonb_build_object('ok', true, 'repetida', true); end if;
  insert into vip_envios (clienta_id, asignacion_id) values (v_cl, s.id) returning id into v_id;
  perform avisos_encolar('caja', 'envio_vip:' || v_id,
    format('📦 %s pidió su envío desde la app', trim(c.nombre || coalesce(' ' || c.apellidos, ''))),
    format('Caja %s. Cotiza la guía y mándale la cotización.', s.caja), 'index.html#/salida/' || s.id);
  return jsonb_build_object('ok', true);
end $$;

-- Permisos: la app (sin sesión de Supabase) solo puede llamar a estas
revoke all on function public.vip_abrir_sesion(uuid), public.vip_clienta(text), public.vip_ip() from public, anon, authenticated;
grant execute on function public.vip_invitacion(text), public.vip_activar(text, text), public.vip_entrar(text, text), public.vip_salir(text),
  public.vip_estado(text), public.vip_quiero(text, text), public.vip_ceder(text, uuid), public.vip_pedir_envio(text) to anon, authenticated;
revoke all on function public.vip_invitar(uuid, boolean, text), public.vip_quitar(uuid) from public, anon;
grant execute on function public.vip_invitar(uuid, boolean, text), public.vip_quitar(uuid) to authenticated;
