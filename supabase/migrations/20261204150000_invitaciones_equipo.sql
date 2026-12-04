-- =====================================================================
-- Invitaciones al equipo: la persona crea su propia cuenta con un enlace de un solo uso
-- y la titular la autoriza desde un aviso en su celular.
--
--  1. La titular crea la invitación en Ajustes → Equipo (elige el nivel) y manda el enlace.
--  2. La persona abre unirse.html, escribe su correo y su contraseña (función `invitacion`).
--  3. A la titular le llega un aviso: Autorizar o Rechazar. Mientras tanto la cuenta no ve nada.
--
--  · El enlace sirve una sola vez y vence a las 48 horas. En la base solo se guarda su huella, no el enlace.
--  · Solo la titular invita, autoriza y da acceso a una cuenta nueva. Las demás Dueñas siguen pudiendo
--    cambiar el nivel de quien ya tiene acceso.
--  · Por invitación no se da el nivel Dueña.
-- =====================================================================

alter table public.equipo add column if not exists titular boolean not null default false;
create unique index if not exists equipo_un_titular on public.equipo ((true)) where titular;

create or replace function public.es_titular() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from equipo where usuario_id = auth.uid() and rol = 'duena' and titular)
$$;

create or replace function public.equipo_nivel_nombre(p_rol text) returns text
language sql immutable as $$
  select case p_rol when 'duena' then 'Dueña' when 'supervisor' then 'Supervisor' when 'operacion' then 'Operación'
                    when 'live' then 'Operación live' when 'presentadora' then 'Host' when 'resurtido' then 'Resurtido' else p_rol end
$$;

create table if not exists public.equipo_solicitudes (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null unique,
  rol text not null check (rol in ('supervisor', 'operacion', 'live', 'presentadora', 'resurtido')),
  para text not null,                 -- a quién se le mandó (lo escribe la titular)
  nombre_host text,                   -- solo para el nivel Host
  estado text not null default 'pendiente'
    check (estado in ('pendiente', 'creando', 'por_autorizar', 'autorizada', 'rechazada', 'cancelada')),
  creada_en timestamptz not null default now(),
  creada_por uuid,
  vence_en timestamptz not null,
  usada_en timestamptz,
  usuario_id uuid references auth.users(id) on delete set null,
  email text,
  resuelta_en timestamptz
);
create index if not exists equipo_solicitudes_estado on public.equipo_solicitudes (estado, creada_en desc);
alter table public.equipo_solicitudes enable row level security;   -- sin políticas: solo por funciones
revoke all on public.equipo_solicitudes from anon, authenticated;

-- ---------- La titular ----------
create or replace function public.equipo_invitar(p_rol text, p_para text, p_nombre_host text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_para text := nullif(trim(regexp_replace(coalesce(p_para, ''), '\s+', ' ', 'g')), '');
  v_host text := nullif(trim(regexp_replace(coalesce(p_nombre_host, ''), '\s+', ' ', 'g')), '');
  v_token text := encode(extensions.gen_random_bytes(24), 'hex');
  v_id uuid;
  v_vence timestamptz := now() + interval '48 hours';
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede invitar.'; end if;
  if p_rol is null or p_rol not in ('supervisor', 'operacion', 'live', 'presentadora', 'resurtido') then
    raise exception 'Elige el nivel de la persona.';
  end if;
  if v_para is null or length(v_para) > 60 then raise exception 'Escribe para quién es la invitación (máximo 60 letras).'; end if;
  if p_rol <> 'presentadora' then v_host := null; end if;
  if v_host is not null and length(v_host) > 40 then raise exception 'El nombre de la host puede tener máximo 40 letras.'; end if;
  if v_host is not null and exists (select 1 from equipo where lower(nombre_host) = lower(v_host)) then
    raise exception 'Ya hay otra host con ese nombre. Ponle algo que las distinga (por ejemplo, su apellido).';
  end if;
  if (select count(*) from equipo_solicitudes where estado = 'pendiente' and vence_en > now()) >= 30 then
    raise exception 'Hay demasiadas invitaciones sin usar. Cancela las que ya no sirvan.';
  end if;
  insert into equipo_solicitudes (token_hash, rol, para, nombre_host, creada_por, vence_en)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), p_rol, v_para, v_host, auth.uid(), v_vence)
  returning id into v_id;
  perform bitacora_anotar('invitación creada', jsonb_build_object('para', v_para, 'nivel', equipo_nivel_nombre(p_rol)));
  return jsonb_build_object('id', v_id, 'token', v_token, 'vence_en', v_vence, 'nivel', equipo_nivel_nombre(p_rol), 'para', v_para);
end $$;
revoke all on function public.equipo_invitar(text, text, text) from public, anon;
grant execute on function public.equipo_invitar(text, text, text) to authenticated, service_role;

create or replace function public.equipo_invitaciones_ver() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_duena() then raise exception 'Solo una dueña puede ver esto.'; end if;
  if not es_titular() then
    return jsonb_build_object('titular', false, 'por_autorizar', '[]'::jsonb, 'pendientes', '[]'::jsonb);
  end if;
  return jsonb_build_object('titular', true,
    'por_autorizar', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'para', s.para, 'email', s.email, 'rol', s.rol,
                                 'nivel', equipo_nivel_nombre(s.rol), 'nombre_host', s.nombre_host, 'usada_en', s.usada_en) order by s.usada_en)
                                from equipo_solicitudes s where s.estado = 'por_autorizar'), '[]'::jsonb),
    'pendientes', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'para', s.para, 'nivel', equipo_nivel_nombre(s.rol),
                              'creada_en', s.creada_en, 'vence_en', s.vence_en) order by s.creada_en desc)
                             from equipo_solicitudes s where s.estado = 'pendiente' and s.vence_en > now()), '[]'::jsonb));
end $$;
revoke all on function public.equipo_invitaciones_ver() from public, anon;
grant execute on function public.equipo_invitaciones_ver() to authenticated, service_role;

create or replace function public.equipo_invitacion_cancelar(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede cancelar invitaciones.'; end if;
  update equipo_solicitudes set estado = 'cancelada', resuelta_en = now() where id = p_id and estado = 'pendiente';
  if not found then raise exception 'Esa invitación ya se usó o ya no existe.'; end if;
end $$;
revoke all on function public.equipo_invitacion_cancelar(uuid) from public, anon;
grant execute on function public.equipo_invitacion_cancelar(uuid) to authenticated, service_role;

create or replace function public.equipo_invitacion_resolver(p_id uuid, p_autorizar boolean) returns text
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; v_host text;
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede autorizar.'; end if;
  select * into s from equipo_solicitudes where id = p_id for update;
  if not found or s.estado <> 'por_autorizar' then raise exception 'Esa solicitud ya se resolvió.'; end if;
  if not coalesce(p_autorizar, false) then
    update equipo_solicitudes set estado = 'rechazada', resuelta_en = now() where id = p_id;
    perform bitacora_anotar('cuenta rechazada', jsonb_build_object('para', s.para, 'email', s.email));
    return 'rechazada';
  end if;
  if s.usuario_id is null or not exists (select 1 from auth.users where id = s.usuario_id) then
    raise exception 'La cuenta de esa persona ya no existe. Mándale una invitación nueva.';
  end if;
  v_host := case when s.rol = 'presentadora' and s.nombre_host is not null
                  and not exists (select 1 from equipo where usuario_id <> s.usuario_id and lower(nombre_host) = lower(s.nombre_host))
                 then s.nombre_host end;
  insert into equipo (usuario_id, email, rol, asignado_por, nombre_host)
  values (s.usuario_id, s.email, s.rol, (select email from auth.users where id = auth.uid()), v_host)
  on conflict (usuario_id) do update
    set rol = excluded.rol, email = excluded.email, asignado_por = excluded.asignado_por,
        nombre_host = coalesce(excluded.nombre_host, equipo.nombre_host), actualizado_en = now();
  if v_host is not null then
    update lives set host_id = s.usuario_id where host_id is null and tipo = 'redes' and lower(trim(coalesce(host, ''))) = lower(v_host);
  end if;
  update equipo_solicitudes set estado = 'autorizada', resuelta_en = now() where id = p_id;
  return 'autorizada';
end $$;
revoke all on function public.equipo_invitacion_resolver(uuid, boolean) from public, anon;
grant execute on function public.equipo_invitacion_resolver(uuid, boolean) to authenticated, service_role;

-- ---------- La persona invitada (página unirse.html) ----------
create or replace function public.equipo_invitacion_ver(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s equipo_solicitudes;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('valida', false, 'motivo', 'invalida'); end if;
  select * into s from equipo_solicitudes where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  if not found or s.estado = 'cancelada' then return jsonb_build_object('valida', false, 'motivo', 'invalida'); end if;
  if s.estado in ('por_autorizar', 'autorizada', 'rechazada') then
    return jsonb_build_object('valida', false, 'motivo', case s.estado when 'autorizada' then 'autorizada' when 'rechazada' then 'invalida' else 'usada' end);
  end if;
  if s.vence_en <= now() then return jsonb_build_object('valida', false, 'motivo', 'vencida'); end if;
  return jsonb_build_object('valida', true, 'para', s.para, 'nivel', equipo_nivel_nombre(s.rol), 'vence_en', s.vence_en);
end $$;
revoke all on function public.equipo_invitacion_ver(text) from public;
grant execute on function public.equipo_invitacion_ver(text) to anon, authenticated, service_role;

-- (Solo el servidor) Aparta la invitación antes de crear la cuenta, para que no se pueda usar dos veces
create or replace function public.equipo_invitacion_reservar(p_token text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then raise exception 'Este enlace no es válido.'; end if;
  update equipo_solicitudes set estado = 'creando', usada_en = now()
   where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
     and vence_en > now()
     and (estado = 'pendiente' or (estado = 'creando' and usada_en < now() - interval '5 minutes'))
  returning id into v_id;
  if v_id is null then raise exception 'Este enlace ya se usó o ya venció. Pide uno nuevo.'; end if;
  return v_id;
end $$;
revoke all on function public.equipo_invitacion_reservar(text) from public, anon, authenticated;
grant execute on function public.equipo_invitacion_reservar(text) to service_role;

create or replace function public.equipo_invitacion_soltar(p_id uuid) returns void
language sql security definer set search_path = public as $$
  update equipo_solicitudes set estado = 'pendiente', usada_en = null where id = p_id and estado = 'creando'
$$;
revoke all on function public.equipo_invitacion_soltar(uuid) from public, anon, authenticated;
grant execute on function public.equipo_invitacion_soltar(uuid) to service_role;

-- (Solo el servidor) La cuenta ya existe: queda esperando a la titular y se le avisa a su celular
create or replace function public.equipo_invitacion_completar(p_id uuid, p_usuario uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes;
begin
  update equipo_solicitudes set estado = 'por_autorizar', usuario_id = p_usuario, email = lower(btrim(p_email)), usada_en = now()
   where id = p_id and estado = 'creando'
  returning * into s;
  if not found then raise exception 'La invitación ya no está disponible.'; end if;
  perform avisos_encolar('equipo', 'invitacion:' || s.id, '🔑 Cuenta nueva por autorizar',
    format('%s creó su cuenta con la invitación de %s. Toca para autorizar o rechazar.', s.para, equipo_nivel_nombre(s.rol)),
    'live.html#ajustes', (select usuario_id from equipo where titular limit 1));
end $$;
revoke all on function public.equipo_invitacion_completar(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.equipo_invitacion_completar(uuid, uuid, text) to service_role;

-- ---------- Dar acceso a mano (Equipo → nivel) ----------
-- Igual que antes, pero: solo la titular le da acceso a una cuenta que todavía no tiene nivel,
-- y nadie más que ella puede cambiar su propio nivel.
create or replace function public.equipo_asignar(p_usuario uuid, p_rol text) returns void
language plpgsql security definer set search_path = public as $$
declare v_email text;
begin
  if not es_duena() then raise exception 'Solo una dueña puede cambiar los accesos.'; end if;
  select email into v_email from auth.users where id = p_usuario;
  if not found then raise exception 'No existe ese usuario.'; end if;
  if exists (select 1 from equipo where titular) and not es_titular() then
    if exists (select 1 from equipo where usuario_id = p_usuario and titular) then
      raise exception 'El nivel de la titular de la cuenta solo lo cambia ella.';
    end if;
    if p_rol is not null and not exists (select 1 from equipo where usuario_id = p_usuario) then
      raise exception 'Solo la titular de la cuenta puede dar acceso a una cuenta nueva.';
    end if;
  end if;
  if p_rol is null then
    delete from equipo where usuario_id = p_usuario;
  elsif p_rol in ('duena', 'supervisor', 'operacion', 'live', 'presentadora', 'resurtido') then
    insert into equipo (usuario_id, email, rol, asignado_por)
    values (p_usuario, v_email, p_rol, (select email from auth.users where id = auth.uid()))
    on conflict (usuario_id) do update
      set rol = excluded.rol, email = excluded.email, asignado_por = excluded.asignado_por, actualizado_en = now();
    -- Si esa cuenta venía de una invitación por autorizar, ya quedó resuelta
    update equipo_solicitudes set estado = 'autorizada', resuelta_en = now() where usuario_id = p_usuario and estado = 'por_autorizar';
  else
    raise exception 'Nivel inválido.';
  end if;
end $$;
