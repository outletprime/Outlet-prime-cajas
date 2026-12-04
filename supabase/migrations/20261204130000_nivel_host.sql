-- =====================================================================
-- Nivel "Host" (es el mismo nivel que antes se llamaba "Presentadora"; por dentro sigue siendo 'presentadora').
--  La host entra al panel y ve SOLO lo suyo:
--    · Mi live: comentarios al momento, prendas que le van pidiendo y a quién pedirle DM
--    · Resultados: por cada live suyo, comentarios, personas, usuarias nuevas, prendas pedidas,
--      por pagar, pagadas, lo cobrado y su comisión
--  No ve lista de espera, teléfonos, domicilios, nombres completos, pagos, guías, ajustes ni a otras hosts:
--  de las clientas solo recibe su usuario y la red. Todo sale por funciones; las tablas siguen cerradas para ella.
--  Las Dueñas ven los resultados de todas las hosts.
-- =====================================================================

-- Con qué nombre presenta (el que sale en las notas de cobro) y su comisión (vacía = no se muestra)
alter table public.equipo add column if not exists nombre_host text;
alter table public.equipo add column if not exists comision numeric(5,2);
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'equipo_comision_rango') then
    alter table public.equipo add constraint equipo_comision_rango check (comision is null or (comision >= 0 and comision <= 100));
  end if;
end $$;
create unique index if not exists equipo_nombre_host_unico on public.equipo (lower(nombre_host)) where nombre_host is not null;

-- De quién es cada live (además del nombre escrito, que se conserva para las notas)
alter table public.lives add column if not exists host_id uuid references auth.users(id) on delete set null;
create index if not exists lives_host_id on public.lives (host_id) where host_id is not null;
create index if not exists live_comentarios_usuario on public.live_comentarios (red, usuario, comentado_en);

-- El historial de "nivel asignado" solo se anota cuando cambia el nivel (no al guardar nombre o comisión)
drop trigger if exists bitacora_equipo on public.equipo;
create trigger bitacora_equipo after insert or delete or update of rol on public.equipo
  for each row execute function public.bitacora_equipo();

-- Al crear un live, si el nombre de la host coincide con una persona de nivel Host, queda ligado a ella
create or replace function public.lives_host_default() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.host := coalesce(nullif(trim(new.host), ''), (select nullif(trim(host), '') from live_config limit 1));
  if new.host_id is null and new.host is not null then
    new.host_id := (select usuario_id from equipo where rol = 'presentadora' and lower(nombre_host) = lower(new.host));
  end if;
  return new;
end $$;

-- Cambiar la host escribiendo su nombre (como hasta ahora): si coincide con una Host, queda ligado
create or replace function public.live_host(p_live uuid, p_host text) returns text
language plpgsql security definer set search_path = public as $$
declare v text := nullif(trim(regexp_replace(coalesce(p_host, ''), '\s+', ' ', 'g')), '');
begin
  if not puede_operar() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  if v is null or length(v) > 40 then raise exception 'Escribe el nombre de la host (máximo 40 letras).'; end if;
  update lives set host = v,
                   host_id = (select usuario_id from equipo where rol = 'presentadora' and lower(nombre_host) = lower(v))
   where id = p_live;
  if not found then raise exception 'No existe ese live.'; end if;
  return v;
end $$;

-- Elegir la host de un live desde la lista de personas con nivel Host
create or replace function public.live_host_elegir(p_live uuid, p_host uuid) returns text
language plpgsql security definer set search_path = public as $$
declare v_e equipo; v text;
begin
  if not puede_operar() then raise exception 'Tu nivel de acceso no permite hacer esto.'; end if;
  select * into v_e from equipo where usuario_id = p_host and rol = 'presentadora';
  if not found then raise exception 'Esa persona no tiene nivel Host.'; end if;
  v := coalesce(v_e.nombre_host, initcap(split_part(v_e.email, '@', 1)));
  update lives set host = left(v, 40), host_id = p_host where id = p_live;
  if not found then raise exception 'No existe ese live.'; end if;
  return v;
end $$;
revoke all on function public.live_host_elegir(uuid, uuid) from public, anon;
grant execute on function public.live_host_elegir(uuid, uuid) to authenticated, service_role;

-- Lista de hosts para elegir al iniciar un live (sin datos de dinero)
create or replace function public.hosts_lista() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not puede_ver() then raise exception 'Tu nivel de acceso no permite ver esto.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('usuario_id', e.usuario_id,
                            'nombre', coalesce(e.nombre_host, initcap(split_part(e.email, '@', 1))),
                            'falta_nombre', e.nombre_host is null)
                          order by lower(coalesce(e.nombre_host, e.email)))
                     from equipo e where e.rol = 'presentadora'), '[]'::jsonb);
end $$;
revoke all on function public.hosts_lista() from public, anon;
grant execute on function public.hosts_lista() to authenticated, service_role;

-- La Dueña guarda con qué nombre presenta una host y su comisión
create or replace function public.equipo_host_datos(p_usuario uuid, p_nombre text, p_comision numeric) returns void
language plpgsql security definer set search_path = public as $$
declare v text := nullif(trim(regexp_replace(coalesce(p_nombre, ''), '\s+', ' ', 'g')), '');
begin
  if not es_duena() then raise exception 'Solo una dueña puede cambiar esto.'; end if;
  if v is not null and length(v) > 40 then raise exception 'El nombre de la host puede tener máximo 40 letras.'; end if;
  if p_comision is not null and (p_comision < 0 or p_comision > 100) then raise exception 'La comisión va de 0 a 100.'; end if;
  if v is not null and exists (select 1 from equipo where usuario_id <> p_usuario and lower(nombre_host) = lower(v)) then
    raise exception 'Ya hay otra host con ese nombre. Ponle algo que las distinga (por ejemplo, su apellido).';
  end if;
  update equipo set nombre_host = v, comision = p_comision, actualizado_en = now()
   where usuario_id = p_usuario and rol = 'presentadora';
  if not found then raise exception 'Esa persona no tiene nivel Host.'; end if;
  -- Los lives sin ligar que llevan su nombre quedan a su cuenta
  if v is not null then
    update lives set host_id = p_usuario where host_id is null and tipo = 'redes' and lower(trim(coalesce(host, ''))) = lower(v);
  end if;
end $$;
revoke all on function public.equipo_host_datos(uuid, text, numeric) from public, anon;
grant execute on function public.equipo_host_datos(uuid, text, numeric) to authenticated, service_role;

-- (Interna) Los lives de una host: los ligados a ella, o los que no tienen dueña y llevan su nombre
create or replace function public.host_lives_de(p_uid uuid) returns setof public.lives
language sql stable security definer set search_path = public as $$
  select l.* from lives l join equipo e on e.usuario_id = p_uid and e.rol = 'presentadora'
   where l.tipo = 'redes'
     and (l.host_id = p_uid
          or (l.host_id is null and e.nombre_host is not null and lower(trim(coalesce(l.host, ''))) = lower(e.nombre_host)))
$$;
revoke all on function public.host_lives_de(uuid) from public, anon, authenticated;

-- (Interna) Números de cada live de una host. La lista de espera no se cuenta en ningún lado.
create or replace function public.host_stats(p_uid uuid, p_max integer default 40)
returns table (live_id uuid, titulo text, estado text, iniciado_en timestamptz, cerrado_en timestamptz, minutos integer,
               comentarios integer, por_red jsonb, personas integer, nuevas integer,
               pedidas integer, por_pagar integer, pagadas integer, sin_concretar integer, cobrado numeric, clientas integer)
language sql stable security definer set search_path = public as $$
  select l.id, l.titulo, l.estado, l.iniciado_en, l.cerrado_en,
         round(extract(epoch from (coalesce(l.cerrado_en, now()) - l.iniciado_en)) / 60)::integer,
         c.comentarios, c.por_red, c.personas, c.nuevas,
         a.pedidas, a.por_pagar, a.pagadas, a.sin_concretar, a.cobrado, a.clientas
    from (select * from host_lives_de(p_uid) h where h.estado in ('activo', 'cerrado') and h.iniciado_en is not null
           order by h.iniciado_en desc limit greatest(1, least(coalesce(p_max, 40), 400))) l
   cross join lateral (
     select (select count(*)::integer from live_comentarios k where k.live_id = l.id and not coalesce(k.simulado, false)) as comentarios,
            coalesce((select jsonb_object_agg(r.red, r.n) from (
                        select k.red, count(*) n from live_comentarios k
                         where k.live_id = l.id and not coalesce(k.simulado, false) group by k.red) r), '{}'::jsonb) as por_red,
            (select count(*)::integer from (select distinct k.red, k.usuario from live_comentarios k
                                             where k.live_id = l.id and not coalesce(k.simulado, false) and k.usuario is not null) u) as personas,
            -- Usuarias nuevas: comentaron en este live y nunca habían comentado en un live anterior
            (select count(*)::integer from (select distinct k.red, k.usuario from live_comentarios k
                                             where k.live_id = l.id and not coalesce(k.simulado, false) and k.usuario is not null) u
              where not exists (select 1 from live_comentarios o
                                 where o.red = u.red and o.usuario = u.usuario and o.live_id is distinct from l.id
                                   and not coalesce(o.simulado, false)
                                   and coalesce(o.comentado_en, o.recibido_en) < l.iniciado_en)) as nuevas) c
   cross join lateral (
     select count(*) filter (where p.estado in ('apartada', 'pagada', 'liberada', 'cancelada'))::integer as pedidas,
            count(*) filter (where p.estado = 'apartada')::integer as por_pagar,
            count(*) filter (where p.estado = 'pagada')::integer as pagadas,
            count(*) filter (where p.estado in ('liberada', 'cancelada'))::integer as sin_concretar,
            coalesce(sum(p.precio) filter (where p.estado = 'pagada'), 0) as cobrado,
            count(distinct p.clienta_id) filter (where p.estado in ('apartada', 'pagada'))::integer as clientas
       from live_apartados p where p.live_id = l.id) a
   order by l.iniciado_en desc
$$;
revoke all on function public.host_stats(uuid, integer) from public, anon, authenticated;

-- Pantalla "Mi live" de la host: solo cuando el live en curso es suyo
create or replace function public.host_pantalla() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_e equipo;
  v_l lives;
  v_mio boolean := false;
begin
  select * into v_e from equipo where usuario_id = v_uid and rol = 'presentadora';
  if not found then raise exception 'Esta pantalla es para el nivel Host.'; end if;
  select * into v_l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1;
  if v_l.id is not null then
    v_mio := exists (select 1 from host_lives_de(v_uid) h where h.id = v_l.id)
          -- todavía no le ponen nombre y es la única host: el live es suyo
          or (v_l.host_id is null and v_e.nombre_host is null and (select count(*) from equipo where rol = 'presentadora') = 1);
  end if;
  if not v_mio then
    return jsonb_build_object('nombre', coalesce(v_e.nombre_host, initcap(split_part(v_e.email, '@', 1))),
      'falta_nombre', v_e.nombre_host is null, 'en_vivo', v_l.id is not null, 'mio', false,
      'dms', '[]'::jsonb, 'pedidas', '[]'::jsonb, 'comentarios', '[]'::jsonb);
  end if;
  return jsonb_build_object(
    'nombre', coalesce(v_e.nombre_host, initcap(split_part(v_e.email, '@', 1))),
    'falta_nombre', v_e.nombre_host is null, 'en_vivo', true, 'mio', true, 'desde', v_l.iniciado_en,
    'n', (select jsonb_build_object(
            'comentarios', (select count(*) from live_comentarios k where k.live_id = v_l.id and not coalesce(k.simulado, false)),
            'personas', (select count(*) from (select distinct k.red, k.usuario from live_comentarios k
                                                where k.live_id = v_l.id and not coalesce(k.simulado, false) and k.usuario is not null) u),
            'pedidas', (select count(*) from live_apartados p where p.live_id = v_l.id and p.estado in ('apartada', 'pagada')),
            'clientas', (select count(distinct p.clienta_id) from live_apartados p where p.live_id = v_l.id and p.estado in ('apartada', 'pagada')))),
    -- A quién pedirle DM (clientas nuevas que fueron las primeras en pedir una prenda)
    'dms', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', d.id, 'red', d.red, 'usuario', d.usuario, 'pedido_en', d.pedido_en,
                'segundos', greatest(0, extract(epoch from (d.vence_en - now())))::integer,
                'prendas', (select array_agg(live_num(r.prenda) order by r.comentario_en) from live_reservas r
                             where r.dm_id = d.id and r.estado = 'provisional'))
              order by d.primer_comentario_en), '[]'::jsonb)
              from live_dm d
             where d.estado = 'esperando'
               and exists (select 1 from live_reservas r where r.dm_id = d.id and r.estado = 'provisional')),
    -- Prendas que ya tienen dueña en este live (sin lista de espera): clave, usuario y red, nada más
    'pedidas', (select coalesce(jsonb_agg(x.j order by x.creado_en desc), '[]'::jsonb) from (
                  select jsonb_build_object('clave', live_num(p.prenda), 'red', p.origen, 'usuario', p.origen_usuario,
                                            'en', p.creado_en, 'pagada', p.estado = 'pagada') j, p.creado_en
                    from live_apartados p where p.live_id = v_l.id and p.estado in ('apartada', 'pagada')
                   order by p.creado_en desc limit 60) x),
    'comentarios', (select coalesce(jsonb_agg(x.j order by x.id desc), '[]'::jsonb) from (
                  select jsonb_build_object('red', k.red, 'usuario', k.usuario, 'texto', left(k.texto, 200),
                                            'en', coalesce(k.comentado_en, k.recibido_en)) j, k.id
                    from live_comentarios k where k.live_id = v_l.id and not coalesce(k.simulado, false)
                   order by k.id desc limit 40) x));
end $$;
revoke all on function public.host_pantalla() from public, anon;
grant execute on function public.host_pantalla() to authenticated, service_role;

-- Resultados de una host: ella ve los suyos; una Dueña elige de quién
create or replace function public.host_resultados(p_host uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_rol text := mi_rol();
  v_obj uuid;
  v_e equipo;
begin
  if v_rol = 'presentadora' then v_obj := auth.uid();
  elsif v_rol = 'duena' then v_obj := p_host;
  else raise exception 'Tu nivel de acceso no permite ver esto.';
  end if;
  select * into v_e from equipo where usuario_id = v_obj and rol = 'presentadora';
  if not found then raise exception 'Esa persona no tiene nivel Host.'; end if;
  return jsonb_build_object(
    'nombre', coalesce(v_e.nombre_host, initcap(split_part(v_e.email, '@', 1))),
    'falta_nombre', v_e.nombre_host is null,
    'comision', v_e.comision,
    'mes', (select jsonb_build_object('lives', count(*), 'comentarios', coalesce(sum(s.comentarios), 0), 'nuevas', coalesce(sum(s.nuevas), 0),
                     'pedidas', coalesce(sum(s.pedidas), 0), 'por_pagar', coalesce(sum(s.por_pagar), 0),
                     'pagadas', coalesce(sum(s.pagadas), 0), 'cobrado', coalesce(sum(s.cobrado), 0))
              from host_stats(v_obj, 400) s where s.iniciado_en > now() - interval '30 days'),
    'lives', coalesce((select jsonb_agg(to_jsonb(s) order by s.iniciado_en desc) from host_stats(v_obj, 40) s), '[]'::jsonb));
end $$;
revoke all on function public.host_resultados(uuid) from public, anon;
grant execute on function public.host_resultados(uuid) to authenticated, service_role;

-- Tablero de las Dueñas: todas las hosts lado a lado (últimos 30 días)
create or replace function public.hosts_resumen() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_duena() then raise exception 'Solo una dueña puede ver esto.'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'usuario_id', e.usuario_id, 'email', e.email,
             'nombre', coalesce(e.nombre_host, initcap(split_part(e.email, '@', 1))),
             'falta_nombre', e.nombre_host is null, 'comision', e.comision,
             'lives', t.lives, 'comentarios', t.comentarios, 'nuevas', t.nuevas, 'pedidas', t.pedidas,
             'por_pagar', t.por_pagar, 'pagadas', t.pagadas, 'cobrado', t.cobrado)
           order by t.cobrado desc, lower(coalesce(e.nombre_host, e.email)))
      from equipo e
     cross join lateral (
       select count(*) lives, coalesce(sum(s.comentarios), 0) comentarios, coalesce(sum(s.nuevas), 0) nuevas,
              coalesce(sum(s.pedidas), 0) pedidas, coalesce(sum(s.por_pagar), 0) por_pagar,
              coalesce(sum(s.pagadas), 0) pagadas, coalesce(sum(s.cobrado), 0) cobrado
         from host_stats(e.usuario_id, 400) s where s.iniciado_en > now() - interval '30 days') t
     where e.rol = 'presentadora'), '[]'::jsonb);
end $$;
revoke all on function public.hosts_resumen() from public, anon;
grant execute on function public.hosts_resumen() to authenticated, service_role;
