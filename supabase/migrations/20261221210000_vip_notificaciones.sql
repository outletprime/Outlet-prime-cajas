-- =====================================================================
-- Notificaciones al celular de la clienta (app Outlet Prime VIP)
-- - La clienta las activa en la app (su teléfono queda en vip_dispositivos).
-- - Se le avisa cuando gana una subasta y cuando una prenda en espera pasa a ser suya.
-- - Las manda la función "avisos-vip" (aparte de los avisos del equipo, que no cambian).
-- =====================================================================
create table if not exists public.vip_dispositivos (
  id uuid primary key default gen_random_uuid(),
  clienta_id uuid not null references public.clientas (id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  activo boolean not null default true,
  creado_en timestamptz not null default now(),
  ultimo_envio timestamptz,
  ultimo_error text
);
create index if not exists vip_dispositivos_clienta on public.vip_dispositivos (clienta_id) where activo;
create table if not exists public.vip_avisos (
  id uuid primary key default gen_random_uuid(),
  clienta_id uuid not null references public.clientas (id) on delete cascade,
  clave text unique,
  titulo text not null,
  cuerpo text,
  url text not null default 'vip.html',
  creado_en timestamptz not null default now(),
  enviado_en timestamptz,
  enviados integer,
  error text
);
alter table public.vip_dispositivos enable row level security;
alter table public.vip_avisos enable row level security;

create or replace function public.vip_avisos_disparar() returns void
language plpgsql security definer set search_path = public as $$
declare v avisos_config;
begin
  if to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null then return; end if;
  select * into v from avisos_config limit 1;
  if v.funcion_url is null or v.funcion_url !~ '/avisos/?$' then return; end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3)'
    using regexp_replace(v.funcion_url, '/avisos/?$', '/avisos-vip'), '{}'::jsonb,
          jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || v.llave_anon, 'apikey', v.llave_anon);
end $$;

create or replace function public.vip_avisos_tras_insertar() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin perform vip_avisos_disparar(); exception when others then null; end;
  return null;
end $$;
drop trigger if exists vip_avisos_tras_insertar on public.vip_avisos;
create trigger vip_avisos_tras_insertar after insert on public.vip_avisos
  for each statement execute function public.vip_avisos_tras_insertar();

-- Deja una notificación para la clienta (solo si tiene un teléfono activado). Nunca truena lo que la llama.
create or replace function public.vip_avisar(p_clienta uuid, p_clave text, p_titulo text, p_cuerpo text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_clienta is null or not exists (select 1 from vip_dispositivos where clienta_id = p_clienta and activo) then return; end if;
  insert into vip_avisos (clienta_id, clave, titulo, cuerpo) values (p_clienta, p_clave, p_titulo, p_cuerpo)
  on conflict (clave) do nothing;
exception when others then null;
end $$;

create or replace function public.vip_avisos_activar(p_sesion text, p_endpoint text, p_p256dh text, p_auth text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_cl uuid := vip_clienta(p_sesion);
begin
  if coalesce(p_endpoint, '') !~ '^https://' or length(p_endpoint) > 1000 or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = ''
     or length(p_p256dh) > 200 or length(p_auth) > 100 then
    raise exception 'Datos de notificación no válidos.';
  end if;
  insert into vip_dispositivos (clienta_id, endpoint, p256dh, auth) values (v_cl, p_endpoint, p_p256dh, p_auth)
  on conflict (endpoint) do update set clienta_id = excluded.clienta_id, p256dh = excluded.p256dh, auth = excluded.auth, activo = true, ultimo_error = null;
  -- máximo 5 teléfonos por clienta: se apagan los más viejos
  update vip_dispositivos set activo = false where clienta_id = v_cl and activo and id not in
    (select id from vip_dispositivos where clienta_id = v_cl and activo order by creado_en desc limit 5);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.vip_avisos_quitar(p_sesion text, p_endpoint text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_cl uuid := vip_clienta(p_sesion);
begin
  delete from vip_dispositivos where clienta_id = v_cl and endpoint = p_endpoint;
  return jsonb_build_object('ok', true);
end $$;

-- La clienta se manda una notificación de prueba a sí misma
create or replace function public.vip_avisos_probar(p_sesion text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_cl uuid := vip_clienta(p_sesion);
begin
  if (select count(*) from vip_avisos where clienta_id = v_cl and creado_en > now() - interval '10 minutes') >= 5 then
    return jsonb_build_object('ok', false);
  end if;
  perform vip_avisar(v_cl, null, 'Outlet Prime VIP', '¡Listo! Aquí te avisamos cuando ganes una prenda.');
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.vip_avisos_disparar(), public.vip_avisar(uuid, text, text, text), public.vip_avisos_tras_insertar() from public, anon, authenticated;
grant execute on function public.vip_avisos_activar(text, text, text, text), public.vip_avisos_quitar(text, text), public.vip_avisos_probar(text) to anon, authenticated;

-- Avisar al ganar una subasta y al pasar de espera a apartada (un renglón en cada función)
do $$
declare d text; n text;
begin
  d := pg_get_functiondef('public.subasta_finalizar(uuid,boolean,text)'::regprocedure);
  if position('vip_avisar' in d) = 0 then
    n := replace(d, 'perform live_recalcular(c.id);
  update live_subastas set estado = ''vendida''',
      'perform live_recalcular(c.id);
  perform vip_avisar(s.ganadora, ''subasta:'' || s.id, format(''¡Ganaste la %s en $%s!'', live_num(s.prenda), s.precio_actual), ''Ya está en tu carrito.'');
  update live_subastas set estado = ''vendida''');
    if n = d then raise exception 'No se encontró el renglón de subasta_finalizar'; end if;
    execute n;
  end if;

  d := pg_get_functiondef('public.live_ofrecer_espera(integer)'::regprocedure);
  if position('vip_avisar' in d) = 0 then
    n := replace(d, 'select * into v_cl from clientas where id = e.clienta_id;',
      'select * into v_cl from clientas where id = e.clienta_id;
  perform vip_avisar(e.clienta_id, ''espera:'' || e.id, format(''¡Ya es tuya la %s!'', live_num(p_prenda)), ''Estaba en espera y se liberó. Ya está en tu carrito.'');');
    if n = d then raise exception 'No se encontró el renglón de live_ofrecer_espera'; end if;
    execute n;
  end if;
end $$;
