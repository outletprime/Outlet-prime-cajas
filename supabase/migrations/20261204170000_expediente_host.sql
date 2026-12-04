-- =====================================================================
-- Expediente del personal: acuerdo de uso de imagen firmado en digital (hosts) e identificación
-- y comprobante de domicilio al registrarse.
--
--  · Al crear una invitación, la titular decide si pide documentos y/o el acuerdo firmado.
--  · A quien ya tiene cuenta se le puede pedir lo mismo con un enlace de un solo uso (sin crear cuenta).
--  · Los documentos viven en un almacén privado ("expedientes"): solo la titular puede verlos o borrarlos.
--  · De cada firma se guarda el texto exacto que se firmó, el nombre, la firma dibujada, la fecha y hora,
--    y una huella del conjunto, para poder demostrar qué se aceptó.
-- =====================================================================

alter table public.equipo_solicitudes add column if not exists pide_documentos boolean not null default false;
alter table public.equipo_solicitudes add column if not exists pide_acuerdo boolean not null default false;
alter table public.equipo_solicitudes add column if not exists para_usuario uuid references auth.users(id) on delete cascade;

-- Texto vigente del acuerdo (la titular lo puede editar; cada cambio sube la versión)
create table if not exists public.equipo_acuerdo_texto (
  tipo text primary key,
  version integer not null default 1,
  titulo text not null,
  texto text not null,
  actualizado_en timestamptz not null default now(),
  actualizado_por text
);
alter table public.equipo_acuerdo_texto enable row level security;
revoke all on public.equipo_acuerdo_texto from anon, authenticated;

insert into public.equipo_acuerdo_texto (tipo, titulo, texto) values ('imagen',
'Autorización de uso de imagen · Outlet Prime',
$t$1. AUTORIZACIÓN. Autorizo de forma expresa a Outlet Prime (en adelante, "la Empresa") a grabar, fotografiar, transmitir y usar mi imagen, mi voz y el nombre con el que me presento, en las transmisiones en vivo en las que participe y en el material que se obtenga de ellas o que se produzca para la Empresa.

2. USOS PERMITIDOS. La Empresa puede usar ese material para promover sus productos y su marca en: publicaciones y transmisiones en redes sociales, campañas publicitarias, anuncios pagados, su sitio web y su panel, y material impreso o promocional.

3. MEDIOS Y TERRITORIO. La autorización aplica para cualquier medio digital o impreso, en México y en el extranjero.

4. VIGENCIA. La autorización dura mientras colabore con la Empresa. Al terminar la colaboración, la Empresa puede seguir usando el material ya producido durante 12 meses más, y después de ese plazo dejará de usarlo en anuncios nuevos. No está obligada a retirar publicaciones anteriores que sigan visibles en sus redes.

5. PAGO. Esta autorización forma parte de la colaboración y de la comisión o pago que acordé con la Empresa; no genera un pago adicional.

6. LÍMITES. La Empresa no usará mi imagen en contextos que dañen mi honra o reputación, ni para fines distintos a promover a la Empresa y sus productos, ni la entregará a terceros para sus propios fines.

7. MIS DATOS. Mi identificación oficial y mi comprobante de domicilio se piden solo para verificar mi identidad y tener mi expediente. Se guardan de forma privada, solo la titular de la Empresa puede verlos y no se comparten con terceros, salvo que una autoridad lo requiera. Puedo pedir en cualquier momento que me los muestren, los corrijan o los eliminen.

8. DECLARACIONES. Declaro que soy mayor de edad, que los datos y documentos que entrego son verdaderos y míos, y que leí y entendí este documento.

9. FIRMA ELECTRÓNICA. Acepto firmar este documento por medios electrónicos y reconozco que mi firma dibujada en pantalla, junto con mi nombre, la fecha y la hora, expresa mi consentimiento igual que mi firma autógrafa.$t$)
on conflict (tipo) do nothing;

-- Lo que entregó cada persona
create table if not exists public.equipo_expedientes (
  id uuid primary key default gen_random_uuid(),
  solicitud_id uuid unique references public.equipo_solicitudes(id) on delete cascade,
  usuario_id uuid references auth.users(id) on delete set null,
  nombre_legal text,
  acuerdo_tipo text,
  acuerdo_version integer,
  acuerdo_titulo text,
  acuerdo_texto text,
  firma text,                 -- la firma dibujada (imagen PNG en texto)
  firmado_en timestamptz,
  firma_ip text,
  firma_agente text,
  acuerdo_huella text,        -- sha256 de texto + nombre + fecha + firma
  archivos jsonb not null default '{}'::jsonb,   -- { id_frente, id_reverso, comprobante } → ruta en el almacén
  creado_en timestamptz not null default now()
);
create index if not exists equipo_expedientes_usuario on public.equipo_expedientes (usuario_id, creado_en desc);
alter table public.equipo_expedientes enable row level security;
revoke all on public.equipo_expedientes from anon, authenticated;

-- Almacén privado para los documentos: solo la titular los ve o los borra (subirlos, solo el servidor)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('expedientes', 'expedientes', false, 8388608, array['image/jpeg', 'image/png', 'application/pdf'])
on conflict (id) do nothing;
drop policy if exists "expedientes_titular_ver" on storage.objects;
create policy "expedientes_titular_ver" on storage.objects for select to authenticated
  using (bucket_id = 'expedientes' and (select public.es_titular()));
drop policy if exists "expedientes_titular_borrar" on storage.objects;
create policy "expedientes_titular_borrar" on storage.objects for delete to authenticated
  using (bucket_id = 'expedientes' and (select public.es_titular()));

-- ---------- La titular ----------
drop function if exists public.equipo_invitar(text, text, text);
create or replace function public.equipo_invitar(p_rol text, p_para text, p_nombre_host text default null,
                                                 p_documentos boolean default false, p_acuerdo boolean default false) returns jsonb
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
  insert into equipo_solicitudes (token_hash, rol, para, nombre_host, creada_por, vence_en, pide_documentos, pide_acuerdo)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), p_rol, v_para, v_host, auth.uid(), v_vence,
          coalesce(p_documentos, false), coalesce(p_acuerdo, false))
  returning id into v_id;
  perform bitacora_anotar('invitación creada', jsonb_build_object('para', v_para, 'nivel', equipo_nivel_nombre(p_rol)));
  return jsonb_build_object('id', v_id, 'token', v_token, 'vence_en', v_vence, 'nivel', equipo_nivel_nombre(p_rol), 'para', v_para);
end $$;
revoke all on function public.equipo_invitar(text, text, text, boolean, boolean) from public, anon;
grant execute on function public.equipo_invitar(text, text, text, boolean, boolean) to authenticated, service_role;

-- Pedirle el acuerdo y/o los documentos a alguien que ya tiene cuenta (enlace de un solo uso, 48 horas)
drop function if exists public.equipo_pedir_expediente(uuid, boolean, boolean);
create or replace function public.equipo_pedir_expediente(p_usuario uuid, p_documentos boolean, p_acuerdo boolean, p_para text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  e equipo;
  v_token text := encode(extensions.gen_random_bytes(24), 'hex');
  v_para text := nullif(trim(regexp_replace(coalesce(p_para, ''), '\s+', ' ', 'g')), '');
  v_vence timestamptz := now() + interval '48 hours';
  v_id uuid;
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede pedir esto.'; end if;
  if not (coalesce(p_documentos, false) or coalesce(p_acuerdo, false)) then raise exception 'Elige qué le vas a pedir.'; end if;
  select * into e from equipo where usuario_id = p_usuario;
  if not found then raise exception 'Esa persona no tiene acceso al sistema.'; end if;
  if e.rol = 'duena' then raise exception 'A una Dueña no se le pide expediente desde aquí.'; end if;
  v_para := left(coalesce(v_para, e.nombre_host, initcap(split_part(e.email, '@', 1))), 60);
  update equipo_solicitudes set estado = 'cancelada', resuelta_en = now() where para_usuario = p_usuario and estado = 'pendiente';
  insert into equipo_solicitudes (token_hash, rol, para, creada_por, vence_en, pide_documentos, pide_acuerdo, para_usuario, email)
  values (encode(extensions.digest(v_token, 'sha256'), 'hex'), e.rol, v_para, auth.uid(), v_vence,
          coalesce(p_documentos, false), coalesce(p_acuerdo, false), p_usuario, e.email)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'token', v_token, 'vence_en', v_vence, 'nivel', equipo_nivel_nombre(e.rol), 'para', v_para);
end $$;
revoke all on function public.equipo_pedir_expediente(uuid, boolean, boolean, text) from public, anon;
grant execute on function public.equipo_pedir_expediente(uuid, boolean, boolean, text) to authenticated, service_role;

create or replace function public.equipo_acuerdo_ver() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede ver esto.'; end if;
  return (select jsonb_build_object('titulo', titulo, 'texto', texto, 'version', version, 'actualizado_en', actualizado_en)
            from equipo_acuerdo_texto where tipo = 'imagen');
end $$;
revoke all on function public.equipo_acuerdo_ver() from public, anon;
grant execute on function public.equipo_acuerdo_ver() to authenticated, service_role;

create or replace function public.equipo_acuerdo_guardar(p_titulo text, p_texto text) returns integer
language plpgsql security definer set search_path = public as $$
declare v_tit text := nullif(trim(coalesce(p_titulo, '')), ''); v_txt text := nullif(trim(coalesce(p_texto, '')), ''); v integer;
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede cambiar el acuerdo.'; end if;
  if v_tit is null or length(v_tit) > 120 then raise exception 'Escribe el título del acuerdo (máximo 120 letras).'; end if;
  if v_txt is null or length(v_txt) < 200 or length(v_txt) > 12000 then raise exception 'El texto del acuerdo debe tener entre 200 y 12,000 letras.'; end if;
  update equipo_acuerdo_texto set titulo = v_tit, texto = v_txt, version = version + 1, actualizado_en = now(),
         actualizado_por = (select email from auth.users where id = auth.uid())
   where tipo = 'imagen' and (titulo <> v_tit or texto <> v_txt)
  returning version into v;
  if v is null then select version into v from equipo_acuerdo_texto where tipo = 'imagen'; end if;
  return v;
end $$;
revoke all on function public.equipo_acuerdo_guardar(text, text) from public, anon;
grant execute on function public.equipo_acuerdo_guardar(text, text) to authenticated, service_role;

-- Lo que ve la titular en Ajustes → Equipo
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
                                 'expediente', (select jsonb_build_object('id', x.id, 'nombre_legal', x.nombre_legal, 'firmado_en', x.firmado_en, 'archivos', x.archivos)
                                                  from equipo_expedientes x where x.solicitud_id = s.id)) order by s.usada_en)
                                from equipo_solicitudes s where s.estado = 'por_autorizar'), '[]'::jsonb),
    'pendientes', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'para', s.para, 'nivel', equipo_nivel_nombre(s.rol),
                              'creada_en', s.creada_en, 'vence_en', s.vence_en, 'ya_tiene_cuenta', s.para_usuario is not null,
                              'pide_documentos', s.pide_documentos, 'pide_acuerdo', s.pide_acuerdo) order by s.creada_en desc)
                             from equipo_solicitudes s where s.estado = 'pendiente' and s.vence_en > now()), '[]'::jsonb),
    -- Por persona: su acuerdo firmado más reciente y sus documentos más recientes
    'expedientes', coalesce((select jsonb_object_agg(u.usuario_id, jsonb_build_object(
                               'acuerdo', (select jsonb_build_object('id', x.id, 'firmado_en', x.firmado_en, 'nombre_legal', x.nombre_legal, 'version', x.acuerdo_version)
                                             from equipo_expedientes x where x.usuario_id = u.usuario_id and x.firmado_en is not null order by x.firmado_en desc limit 1),
                               'documentos', (select jsonb_build_object('id', x.id, 'creado_en', x.creado_en, 'archivos', x.archivos)
                                                from equipo_expedientes x where x.usuario_id = u.usuario_id and x.archivos <> '{}'::jsonb order by x.creado_en desc limit 1)))
                              from (select distinct usuario_id from equipo_expedientes where usuario_id is not null) u), '{}'::jsonb));
end $$;

-- El acuerdo firmado completo (para verlo o imprimirlo)
create or replace function public.equipo_expediente_acuerdo(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede ver esto.'; end if;
  return (select jsonb_build_object('titulo', x.acuerdo_titulo, 'texto', x.acuerdo_texto, 'version', x.acuerdo_version,
                   'nombre_legal', x.nombre_legal, 'firma', x.firma, 'firmado_en', x.firmado_en, 'huella', x.acuerdo_huella,
                   'email', coalesce((select email from auth.users where id = x.usuario_id), (select email from equipo_solicitudes where id = x.solicitud_id)))
            from equipo_expedientes x where x.id = p_id and x.firmado_en is not null);
end $$;
revoke all on function public.equipo_expediente_acuerdo(uuid) from public, anon;
grant execute on function public.equipo_expediente_acuerdo(uuid) to authenticated, service_role;

-- Al rechazar una cuenta, su expediente se borra (los archivos los quita el panel del almacén)
create or replace function public.equipo_invitacion_resolver(p_id uuid, p_autorizar boolean) returns text
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; v_host text;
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

-- ---------- La persona (página unirse.html) ----------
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
    'acuerdo', case when s.pide_acuerdo then (select jsonb_build_object('titulo', titulo, 'texto', texto, 'version', version)
                                                from equipo_acuerdo_texto where tipo = 'imagen') end);
end $$;

-- (Solo el servidor) Qué pide una invitación vigente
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
                            'para_usuario', s.para_usuario, 'email', s.email);
end $$;
revoke all on function public.equipo_invitacion_info(text) from public, anon, authenticated;
grant execute on function public.equipo_invitacion_info(text) to service_role;

-- (Solo el servidor) Guarda lo que entregó: la firma del acuerdo vigente y dónde quedaron sus documentos
create or replace function public.equipo_expediente_guardar(p_solicitud uuid, p_usuario uuid, p_nombre_legal text, p_firma text,
                                                            p_ip text, p_agente text, p_archivos jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; a equipo_acuerdo_texto; v_id uuid; v_ahora timestamptz := now();
        v_nombre text := nullif(trim(regexp_replace(coalesce(p_nombre_legal, ''), '\s+', ' ', 'g')), '');
begin
  select * into s from equipo_solicitudes where id = p_solicitud and estado = 'creando';
  if not found then raise exception 'La invitación ya no está disponible.'; end if;
  if s.pide_acuerdo then
    if v_nombre is null or length(v_nombre) < 5 or length(v_nombre) > 120 then raise exception 'Escribe tu nombre completo.'; end if;
    if coalesce(p_firma, '') !~ '^data:image/png;base64,' or length(p_firma) < 800 or length(p_firma) > 400000 then
      raise exception 'Falta tu firma.';
    end if;
    select * into a from equipo_acuerdo_texto where tipo = 'imagen';
  end if;
  if s.pide_documentos and not (coalesce(p_archivos, '{}'::jsonb) ? 'id_frente' and p_archivos ? 'comprobante') then
    raise exception 'Faltan tu identificación o tu comprobante de domicilio.';
  end if;
  insert into equipo_expedientes (solicitud_id, usuario_id, nombre_legal, acuerdo_tipo, acuerdo_version, acuerdo_titulo, acuerdo_texto,
                                  firma, firmado_en, firma_ip, firma_agente, acuerdo_huella, archivos)
  values (p_solicitud, p_usuario, v_nombre,
          case when s.pide_acuerdo then 'imagen' end, case when s.pide_acuerdo then a.version end,
          case when s.pide_acuerdo then a.titulo end, case when s.pide_acuerdo then a.texto end,
          case when s.pide_acuerdo then p_firma end, case when s.pide_acuerdo then v_ahora end,
          left(p_ip, 80), left(p_agente, 300),
          case when s.pide_acuerdo then encode(extensions.digest(a.texto || '|' || v_nombre || '|' || v_ahora::text || '|' || p_firma, 'sha256'), 'hex') end,
          case when s.pide_documentos then coalesce(p_archivos, '{}'::jsonb) else '{}'::jsonb end)
  on conflict (solicitud_id) do update
    set usuario_id = excluded.usuario_id, nombre_legal = excluded.nombre_legal, acuerdo_tipo = excluded.acuerdo_tipo,
        acuerdo_version = excluded.acuerdo_version, acuerdo_titulo = excluded.acuerdo_titulo, acuerdo_texto = excluded.acuerdo_texto,
        firma = excluded.firma, firmado_en = excluded.firmado_en, firma_ip = excluded.firma_ip, firma_agente = excluded.firma_agente,
        acuerdo_huella = excluded.acuerdo_huella, archivos = excluded.archivos
  returning id into v_id;
  return v_id;
end $$;
revoke all on function public.equipo_expediente_guardar(uuid, uuid, text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.equipo_expediente_guardar(uuid, uuid, text, text, text, text, jsonb) to service_role;

-- (Solo el servidor) Si algo falla después de guardar, se quita lo guardado
create or replace function public.equipo_invitacion_soltar(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from equipo_expedientes where solicitud_id = p_id and exists (select 1 from equipo_solicitudes where id = p_id and estado = 'creando');
  update equipo_solicitudes set estado = 'pendiente', usada_en = null where id = p_id and estado = 'creando';
end $$;

-- (Solo el servidor) Cierra el registro. Cuenta nueva: queda por autorizar. Quien ya tenía cuenta: solo se avisa.
create or replace function public.equipo_invitacion_completar(p_id uuid, p_usuario uuid, p_email text) returns void
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; v_tit uuid := (select usuario_id from equipo where titular limit 1);
begin
  select * into s from equipo_solicitudes where id = p_id and estado = 'creando' for update;
  if not found then raise exception 'La invitación ya no está disponible.'; end if;
  if s.para_usuario is not null then
    update equipo_solicitudes set estado = 'autorizada', usuario_id = s.para_usuario, usada_en = now(), resuelta_en = now() where id = p_id;
    perform avisos_encolar('equipo', 'expediente:' || s.id, '📄 Expediente entregado',
      format('%s ya %s. Toca para verlo.', s.para,
             case when s.pide_acuerdo and s.pide_documentos then 'firmó el acuerdo y subió sus documentos'
                  when s.pide_acuerdo then 'firmó el acuerdo' else 'subió sus documentos' end),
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
