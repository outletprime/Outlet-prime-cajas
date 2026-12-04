-- =====================================================================
-- Las hosts dan sus redes sociales al registrarse (TikTok, Facebook, Instagram, YouTube u otra).
--  · Solo el nombre de usuario o el enlace del perfil: nunca contraseñas.
--  · Quedan en su expediente y, al autorizar su cuenta, en su ficha del equipo (equipo.redes).
--  · La parte del acuerdo para hosts incluye la obligación de darlas y mantenerlas al día.
-- =====================================================================

alter table public.equipo add column if not exists redes jsonb not null default '{}'::jsonb;
alter table public.equipo_expedientes add column if not exists redes jsonb not null default '{}'::jsonb;

-- (Interna) Deja solo las redes conocidas, sin espacios ni arrobas de más
create or replace function public.equipo_redes_limpias(p jsonb) returns jsonb
language sql immutable as $$
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb)
    from (select k, left(regexp_replace(trim(coalesce(p ->> k, '')), '^@+', ''), 120) v
            from unnest(array['tiktok', 'facebook', 'instagram', 'youtube', 'otra']) k) x
   where v <> ''
$$;

-- La parte para hosts ahora también habla de sus redes (solo si nadie la ha cambiado ni firmado)
update public.equipo_acuerdo_texto set titulo = 'Uso de imagen y redes sociales', actualizado_en = now(),
       texto = texto || $t$

7. MIS REDES SOCIALES. Doy a la Empresa los nombres de usuario o enlaces de mis cuentas de Facebook, Instagram, TikTok y YouTube, y de cualquier otra red en la que transmita o promueva para la Empresa. Declaro que esas cuentas son mías. Autorizo a la Empresa a leer los comentarios públicos de mis transmisiones para registrar los pedidos, y a etiquetar o mencionar mis cuentas en su publicidad. Avisaré a la Empresa si abro, cambio o cierro alguna de ellas. La Empresa nunca me pedirá mis contraseñas.$t$
 where tipo = 'imagen' and version = 1 and position('MIS REDES SOCIALES' in texto) = 0
   and not exists (select 1 from public.equipo_expedientes where firmado_en is not null);

-- La persona ve si tiene que dar sus redes (las hosts, siempre)
create or replace function public.equipo_invitacion_ver(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s equipo_solicitudes;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return jsonb_build_object('valida', false, 'motivo', 'invalida'); end if;
  select * into s from equipo_solicitudes where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  if not found or s.estado = 'cancelada' then return jsonb_build_object('valida', false, 'motivo', 'invalida'); end if;
  if s.estado in ('por_autorizar', 'autorizada', 'rechazada') then
    return jsonb_build_object('valida', false, 'motivo', case when s.estado = 'rechazada' then 'invalida'
                                                              when s.para_usuario is not null then 'entregado'
                                                              when s.estado = 'autorizada' then 'autorizada' else 'usada' end);
  end if;
  if s.vence_en <= now() then return jsonb_build_object('valida', false, 'motivo', 'vencida'); end if;
  return jsonb_build_object('valida', true, 'para', s.para, 'nivel', equipo_nivel_nombre(s.rol), 'vence_en', s.vence_en,
    'ya_tiene_cuenta', s.para_usuario is not null, 'pide_documentos', s.pide_documentos, 'pide_acuerdo', s.pide_acuerdo,
    'pide_redes', s.rol = 'presentadora',
    'redes', case when s.rol = 'presentadora' and s.para_usuario is not null then (select redes from equipo where usuario_id = s.para_usuario) end,
    'acuerdo', case when s.pide_acuerdo then equipo_acuerdo_para(s.rol) end);
end $$;

create or replace function public.equipo_invitacion_info(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s equipo_solicitudes;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then raise exception 'Este enlace no es válido.'; end if;
  select * into s from equipo_solicitudes where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  if not found or s.estado <> 'pendiente' or s.vence_en <= now() then
    raise exception 'Este enlace ya se usó o ya venció. Pide uno nuevo.';
  end if;
  return jsonb_build_object('id', s.id, 'pide_documentos', s.pide_documentos, 'pide_acuerdo', s.pide_acuerdo,
                            'pide_redes', s.rol = 'presentadora', 'para_usuario', s.para_usuario, 'email', s.email);
end $$;

-- (Solo el servidor) Guarda lo que entregó: firma, documentos y, si es host, sus redes
drop function if exists public.equipo_expediente_guardar(uuid, uuid, text, text, text, text, jsonb);
create or replace function public.equipo_expediente_guardar(p_solicitud uuid, p_usuario uuid, p_nombre_legal text, p_firma text,
                                                            p_ip text, p_agente text, p_archivos jsonb, p_redes jsonb default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; a jsonb; v_id uuid; v_ahora timestamptz := now();
        v_nombre text := nullif(trim(regexp_replace(coalesce(p_nombre_legal, ''), '\s+', ' ', 'g')), '');
        v_redes jsonb := equipo_redes_limpias(p_redes);
begin
  select * into s from equipo_solicitudes where id = p_solicitud and estado = 'creando';
  if not found then raise exception 'La invitación ya no está disponible.'; end if;
  if s.pide_acuerdo then
    if v_nombre is null or length(v_nombre) < 5 or length(v_nombre) > 120 then raise exception 'Escribe tu nombre completo.'; end if;
    if coalesce(p_firma, '') !~ '^data:image/png;base64,' or length(p_firma) < 800 or length(p_firma) > 400000 then
      raise exception 'Falta tu firma.';
    end if;
    a := equipo_acuerdo_para(s.rol);
  end if;
  if s.pide_documentos and not (coalesce(p_archivos, '{}'::jsonb) ? 'id_frente' and p_archivos ? 'comprobante') then
    raise exception 'Faltan tu identificación o tu comprobante de domicilio.';
  end if;
  -- (si la página que usó todavía no manda redes, p_redes llega vacío y no se exige)
  if s.rol = 'presentadora' and p_redes is not null and v_redes = '{}'::jsonb then
    raise exception 'Escribe por lo menos una de tus redes sociales.';
  end if;
  if s.rol <> 'presentadora' then v_redes := '{}'::jsonb; end if;
  insert into equipo_expedientes (solicitud_id, usuario_id, nombre_legal, acuerdo_tipo, acuerdo_version, acuerdo_version_txt, acuerdo_titulo, acuerdo_texto,
                                  firma, firmado_en, firma_ip, firma_agente, acuerdo_huella, archivos, redes)
  values (p_solicitud, p_usuario, v_nombre,
          case when s.pide_acuerdo then (case when s.rol = 'presentadora' then 'confidencialidad+imagen' else 'confidencialidad' end) end,
          case when s.pide_acuerdo then (select version from equipo_acuerdo_texto where tipo = 'confidencialidad') end,
          case when s.pide_acuerdo then a->>'version' end,
          case when s.pide_acuerdo then a->>'titulo' end, case when s.pide_acuerdo then a->>'texto' end,
          case when s.pide_acuerdo then p_firma end, case when s.pide_acuerdo then v_ahora end,
          left(p_ip, 80), left(p_agente, 300),
          case when s.pide_acuerdo then encode(extensions.digest((a->>'texto') || '|' || v_nombre || '|' || v_ahora::text || '|' || p_firma, 'sha256'), 'hex') end,
          case when s.pide_documentos then coalesce(p_archivos, '{}'::jsonb) else '{}'::jsonb end, v_redes)
  on conflict (solicitud_id) do update
    set usuario_id = excluded.usuario_id, nombre_legal = excluded.nombre_legal, acuerdo_tipo = excluded.acuerdo_tipo,
        acuerdo_version = excluded.acuerdo_version, acuerdo_version_txt = excluded.acuerdo_version_txt,
        acuerdo_titulo = excluded.acuerdo_titulo, acuerdo_texto = excluded.acuerdo_texto,
        firma = excluded.firma, firmado_en = excluded.firmado_en, firma_ip = excluded.firma_ip, firma_agente = excluded.firma_agente,
        acuerdo_huella = excluded.acuerdo_huella, archivos = excluded.archivos, redes = excluded.redes
  returning id into v_id;
  return v_id;
end $$;
revoke all on function public.equipo_expediente_guardar(uuid, uuid, text, text, text, text, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.equipo_expediente_guardar(uuid, uuid, text, text, text, text, jsonb, jsonb) to service_role;

-- Al autorizar, las redes pasan a la ficha de la host
create or replace function public.equipo_invitacion_resolver(p_id uuid, p_autorizar boolean) returns text
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; v_host text; v_redes jsonb;
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede autorizar.'; end if;
  select * into s from equipo_solicitudes where id = p_id for update;
  if not found or s.estado <> 'por_autorizar' then raise exception 'Esa solicitud ya se resolvió.'; end if;
  if not coalesce(p_autorizar, false) then
    delete from equipo_expedientes where solicitud_id = p_id;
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
  select redes into v_redes from equipo_expedientes where solicitud_id = p_id;
  insert into equipo (usuario_id, email, rol, asignado_por, nombre_host, redes)
  values (s.usuario_id, s.email, s.rol, (select email from auth.users where id = auth.uid()), v_host, coalesce(v_redes, '{}'::jsonb))
  on conflict (usuario_id) do update
    set rol = excluded.rol, email = excluded.email, asignado_por = excluded.asignado_por,
        nombre_host = coalesce(excluded.nombre_host, equipo.nombre_host),
        redes = case when excluded.redes <> '{}'::jsonb then excluded.redes else equipo.redes end, actualizado_en = now();
  if v_host is not null then
    update lives set host_id = s.usuario_id where host_id is null and tipo = 'redes' and lower(trim(coalesce(host, ''))) = lower(v_host);
  end if;
  update equipo_solicitudes set estado = 'autorizada', resuelta_en = now() where id = p_id;
  return 'autorizada';
end $$;

-- Quien ya tenía cuenta: sus redes se actualizan en cuanto entrega
create or replace function public.equipo_invitacion_completar(p_id uuid, p_usuario uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; v_tit uuid := (select usuario_id from equipo where titular limit 1); v_redes jsonb;
begin
  select * into s from equipo_solicitudes where id = p_id and estado = 'creando' for update;
  if not found then raise exception 'La invitación ya no está disponible.'; end if;
  if s.para_usuario is not null then
    update equipo_solicitudes set estado = 'autorizada', usuario_id = s.para_usuario, usada_en = now(), resuelta_en = now() where id = p_id;
    select redes into v_redes from equipo_expedientes where solicitud_id = p_id;
    if coalesce(v_redes, '{}'::jsonb) <> '{}'::jsonb then
      update equipo set redes = v_redes, actualizado_en = now() where usuario_id = s.para_usuario;
    end if;
    perform avisos_encolar('equipo', 'expediente:' || s.id, '📄 Expediente entregado',
      format('%s ya %s. Toca para verlo.', s.para,
             case when s.pide_acuerdo and s.pide_documentos then 'firmó el acuerdo y subió sus documentos'
                  when s.pide_acuerdo then 'firmó el acuerdo' when s.pide_documentos then 'subió sus documentos' else 'entregó lo que le pediste' end),
      'live.html#ajustes', v_tit);
  else
    update equipo_solicitudes set estado = 'por_autorizar', usuario_id = p_usuario, email = lower(btrim(p_email)), usada_en = now() where id = p_id;
    perform avisos_encolar('equipo', 'invitacion:' || s.id, '🔑 Cuenta nueva por autorizar',
      format('%s creó su cuenta con la invitación de %s%s. Toca para autorizar o rechazar.', s.para, equipo_nivel_nombre(s.rol),
             case when s.pide_acuerdo and s.pide_documentos then ', firmó el acuerdo y subió sus documentos'
                  when s.pide_acuerdo then ' y firmó el acuerdo' when s.pide_documentos then ' y subió sus documentos' else '' end),
      'live.html#ajustes', v_tit);
  end if;
end $$;

-- La titular ve las redes de quien está por autorizar
create or replace function public.equipo_invitaciones_ver() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_duena() then raise exception 'Solo una dueña puede ver esto.'; end if;
  if not es_titular() then
    return jsonb_build_object('titular', false, 'por_autorizar', '[]'::jsonb, 'pendientes', '[]'::jsonb, 'expedientes', '{}'::jsonb);
  end if;
  return jsonb_build_object('titular', true,
    'por_autorizar', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'para', s.para, 'email', s.email, 'rol', s.rol,
                                 'nivel', equipo_nivel_nombre(s.rol), 'nombre_host', s.nombre_host, 'usada_en', s.usada_en,
                                 'expediente', (select jsonb_build_object('id', x.id, 'nombre_legal', x.nombre_legal, 'firmado_en', x.firmado_en,
                                                         'archivos', x.archivos, 'redes', x.redes)
                                                  from equipo_expedientes x where x.solicitud_id = s.id)) order by s.usada_en)
                                from equipo_solicitudes s where s.estado = 'por_autorizar'), '[]'::jsonb),
    'pendientes', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'para', s.para, 'nivel', equipo_nivel_nombre(s.rol),
                              'creada_en', s.creada_en, 'vence_en', s.vence_en, 'ya_tiene_cuenta', s.para_usuario is not null,
                              'pide_documentos', s.pide_documentos, 'pide_acuerdo', s.pide_acuerdo) order by s.creada_en desc)
                             from equipo_solicitudes s where s.estado = 'pendiente' and s.vence_en > now()), '[]'::jsonb),
    'expedientes', coalesce((select jsonb_object_agg(u.usuario_id, jsonb_build_object(
                               'acuerdo', (select jsonb_build_object('id', x.id, 'firmado_en', x.firmado_en, 'nombre_legal', x.nombre_legal,
                                                    'version', coalesce(x.acuerdo_version_txt, x.acuerdo_version::text),
                                                    'con_imagen', coalesce(x.acuerdo_tipo, '') like '%imagen%')
                                             from equipo_expedientes x where x.usuario_id = u.usuario_id and x.firmado_en is not null order by x.firmado_en desc limit 1),
                               'documentos', (select jsonb_build_object('id', x.id, 'creado_en', x.creado_en, 'archivos', x.archivos)
                                                from equipo_expedientes x where x.usuario_id = u.usuario_id and x.archivos <> '{}'::jsonb order by x.creado_en desc limit 1)))
                              from (select distinct usuario_id from equipo_expedientes where usuario_id is not null) u), '{}'::jsonb));
end $$;
