-- =====================================================================
-- Acuerdo de confidencialidad y cuidado de clientes (lo firma todo el personal) + uso de imagen (solo hosts).
--
--  · Son dos textos que la titular puede editar por separado ('confidencialidad' e 'imagen').
--  · Quien no es host firma solo el de confidencialidad; la host firma un documento con las dos partes.
--  · De cada firma se guarda el texto completo que vio la persona y la versión de cada parte (p. ej. "C1-I1").
-- =====================================================================

alter table public.equipo_expedientes add column if not exists acuerdo_version_txt text;

insert into public.equipo_acuerdo_texto (tipo, titulo, texto) values ('confidencialidad',
'Acuerdo de confidencialidad y cuidado de clientes · Outlet Prime',
$t$1. CLIENTES DE LA MARCA. Reconozco que las personas que compran, se registran o participan en los lives y canales de Outlet Prime (en adelante, "la Empresa"), así como la comunidad, el alcance y las ventas que se generan con su marca, sus transmisiones, su publicidad, su inventario y su sistema, son de la Empresa.

2. NO USARLOS PARA FINES PROPIOS. No usaré a esos clientes ni ese crecimiento en beneficio propio o de otra persona o negocio. En particular: no les ofreceré ni venderé productos por mi cuenta o para otro negocio; no los invitaré a otras cuentas, grupos, páginas o tiendas; y no cobraré ventas de la Empresa por fuera de sus medios de cobro.

3. SI TRANSMITO DESDE MIS PROPIAS CUENTAS. Las personas que compren en esos lives quedan registradas como clientes de la Empresa y les aplican estas mismas reglas. Mis seguidores siguen siendo míos, pero no usaré los lives, la marca, el inventario ni los datos de la Empresa para vender por mi cuenta o para otro negocio.

4. DATOS DE LOS CLIENTES. Los datos que los clientes entregan (nombre, teléfono, domicilio, usuario de redes, compras y pagos) son confidenciales. Solo los usaré para hacer mi trabajo dentro del sistema de la Empresa. No los copiaré, fotografiaré, descargaré ni compartiré; no los guardaré en mis dispositivos o cuentas personales; y no contactaré a los clientes por mis medios personales, salvo que la Empresa me lo indique.

5. INFORMACIÓN DE LA EMPRESA. También es confidencial lo que conozca por mi trabajo: precios de compra, proveedores, ventas, procesos y accesos. Mi usuario y mi contraseña del sistema son personales y no los comparto con nadie.

6. AL TERMINAR MI COLABORACIÓN. Dejaré de usar los accesos y materiales de la Empresa y borraré cualquier dato de clientes que tenga en mi poder. La obligación de cuidar los datos de los clientes no tiene fecha de término. La de no ofrecerles productos por mi cuenta o para otro negocio dura 12 meses después de terminar.

7. INCUMPLIMIENTO. Si no cumplo con lo anterior, la Empresa puede retirar mi acceso de inmediato y reclamar los daños que le cause, conforme a la ley.

8. MIS DATOS. Mi identificación oficial y mi comprobante de domicilio se piden solo para verificar mi identidad y tener mi expediente. Se guardan de forma privada, solo la titular de la Empresa puede verlos y no se comparten con terceros, salvo que una autoridad lo requiera. Puedo pedir en cualquier momento que me los muestren, los corrijan o los eliminen.

9. DECLARACIONES Y FIRMA ELECTRÓNICA. Declaro que soy mayor de edad, que los datos y documentos que entrego son verdaderos y míos, y que leí y entendí este documento. Acepto firmarlo por medios electrónicos y reconozco que mi firma dibujada en pantalla, junto con mi nombre, la fecha y la hora, expresa mi consentimiento igual que mi firma autógrafa.$t$)
on conflict (tipo) do nothing;

-- La parte de imagen queda solo con lo de imagen (lo general pasó al acuerdo de confidencialidad).
-- Solo se reemplaza si nadie la ha cambiado ni firmado todavía.
update public.equipo_acuerdo_texto set titulo = 'Autorización de uso de imagen', actualizado_en = now(), texto =
$t$1. AUTORIZACIÓN. Autorizo de forma expresa a la Empresa a grabar, fotografiar, transmitir y usar mi imagen, mi voz y el nombre con el que me presento, en las transmisiones en vivo en las que participe y en el material que se obtenga de ellas o que se produzca para la Empresa.

2. USOS PERMITIDOS. La Empresa puede usar ese material para promover sus productos y su marca en: publicaciones y transmisiones en redes sociales, campañas publicitarias, anuncios pagados, su sitio web y su panel, y material impreso o promocional.

3. MEDIOS Y TERRITORIO. La autorización aplica para cualquier medio digital o impreso, en México y en el extranjero.

4. VIGENCIA. La autorización dura mientras colabore con la Empresa. Al terminar la colaboración, la Empresa puede seguir usando el material ya producido durante 12 meses más, y después de ese plazo dejará de usarlo en anuncios nuevos. No está obligada a retirar publicaciones anteriores que sigan visibles en sus redes.

5. PAGO. Esta autorización forma parte de la colaboración y de la comisión o pago que acordé con la Empresa; no genera un pago adicional.

6. LÍMITES. La Empresa no usará mi imagen en contextos que dañen mi honra o reputación, ni para fines distintos a promover a la Empresa y sus productos, ni la entregará a terceros para sus propios fines.$t$
 where tipo = 'imagen' and version = 1 and not exists (select 1 from public.equipo_expedientes where firmado_en is not null);

-- (Interna) El documento que le toca firmar a cada nivel
create or replace function public.equipo_acuerdo_para(p_rol text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when p_rol = 'presentadora' and i.tipo is not null then
    jsonb_build_object('titulo', 'Acuerdo de colaboración · Outlet Prime',
      'texto', 'PRIMERA PARTE · ' || c.titulo || E'\n\n' || c.texto || E'\n\n\nSEGUNDA PARTE · ' || i.titulo || E'\n\n' || i.texto,
      'version', 'C' || c.version || '-I' || i.version)
  else jsonb_build_object('titulo', c.titulo, 'texto', c.texto, 'version', 'C' || c.version) end
    from equipo_acuerdo_texto c left join equipo_acuerdo_texto i on i.tipo = 'imagen'
   where c.tipo = 'confidencialidad'
$$;
revoke all on function public.equipo_acuerdo_para(text) from public, anon, authenticated;

-- Los dos textos, para que la titular los edite
create or replace function public.equipo_acuerdo_ver() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede ver esto.'; end if;
  return (select jsonb_object_agg(tipo, jsonb_build_object('titulo', titulo, 'texto', texto, 'version', version, 'actualizado_en', actualizado_en))
            from equipo_acuerdo_texto where tipo in ('confidencialidad', 'imagen'));
end $$;

drop function if exists public.equipo_acuerdo_guardar(text, text);
create or replace function public.equipo_acuerdo_guardar(p_tipo text, p_titulo text, p_texto text) returns integer
language plpgsql security definer set search_path = public as $$
declare v_tit text := nullif(trim(coalesce(p_titulo, '')), ''); v_txt text := nullif(trim(coalesce(p_texto, '')), ''); v integer;
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede cambiar el acuerdo.'; end if;
  if p_tipo is null or p_tipo not in ('confidencialidad', 'imagen') then raise exception 'Acuerdo desconocido.'; end if;
  if v_tit is null or length(v_tit) > 120 then raise exception 'Escribe el título del acuerdo (máximo 120 letras).'; end if;
  if v_txt is null or length(v_txt) < 200 or length(v_txt) > 12000 then raise exception 'El texto del acuerdo debe tener entre 200 y 12,000 letras.'; end if;
  update equipo_acuerdo_texto set titulo = v_tit, texto = v_txt, version = version + 1, actualizado_en = now(),
         actualizado_por = (select email from auth.users where id = auth.uid())
   where tipo = p_tipo and (titulo <> v_tit or texto <> v_txt)
  returning version into v;
  if v is null then select version into v from equipo_acuerdo_texto where tipo = p_tipo; end if;
  return v;
end $$;
revoke all on function public.equipo_acuerdo_guardar(text, text, text) from public, anon;
grant execute on function public.equipo_acuerdo_guardar(text, text, text) to authenticated, service_role;

-- La persona ve el documento que le toca según su nivel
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
    'acuerdo', case when s.pide_acuerdo then equipo_acuerdo_para(s.rol) end);
end $$;

-- (Solo el servidor) Guarda la firma con el documento completo que vio la persona
create or replace function public.equipo_expediente_guardar(p_solicitud uuid, p_usuario uuid, p_nombre_legal text, p_firma text,
                                                            p_ip text, p_agente text, p_archivos jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare s equipo_solicitudes; a jsonb; v_id uuid; v_ahora timestamptz := now();
        v_nombre text := nullif(trim(regexp_replace(coalesce(p_nombre_legal, ''), '\s+', ' ', 'g')), '');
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
  insert into equipo_expedientes (solicitud_id, usuario_id, nombre_legal, acuerdo_tipo, acuerdo_version, acuerdo_version_txt, acuerdo_titulo, acuerdo_texto,
                                  firma, firmado_en, firma_ip, firma_agente, acuerdo_huella, archivos)
  values (p_solicitud, p_usuario, v_nombre,
          case when s.pide_acuerdo then (case when s.rol = 'presentadora' then 'confidencialidad+imagen' else 'confidencialidad' end) end,
          case when s.pide_acuerdo then (select version from equipo_acuerdo_texto where tipo = 'confidencialidad') end,
          case when s.pide_acuerdo then a->>'version' end,
          case when s.pide_acuerdo then a->>'titulo' end, case when s.pide_acuerdo then a->>'texto' end,
          case when s.pide_acuerdo then p_firma end, case when s.pide_acuerdo then v_ahora end,
          left(p_ip, 80), left(p_agente, 300),
          case when s.pide_acuerdo then encode(extensions.digest((a->>'texto') || '|' || v_nombre || '|' || v_ahora::text || '|' || p_firma, 'sha256'), 'hex') end,
          case when s.pide_documentos then coalesce(p_archivos, '{}'::jsonb) else '{}'::jsonb end)
  on conflict (solicitud_id) do update
    set usuario_id = excluded.usuario_id, nombre_legal = excluded.nombre_legal, acuerdo_tipo = excluded.acuerdo_tipo,
        acuerdo_version = excluded.acuerdo_version, acuerdo_version_txt = excluded.acuerdo_version_txt,
        acuerdo_titulo = excluded.acuerdo_titulo, acuerdo_texto = excluded.acuerdo_texto,
        firma = excluded.firma, firmado_en = excluded.firmado_en, firma_ip = excluded.firma_ip, firma_agente = excluded.firma_agente,
        acuerdo_huella = excluded.acuerdo_huella, archivos = excluded.archivos
  returning id into v_id;
  return v_id;
end $$;

-- El acuerdo firmado completo (para verlo o imprimirlo), con la versión de cada parte
create or replace function public.equipo_expediente_acuerdo(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_titular() then raise exception 'Solo la titular de la cuenta puede ver esto.'; end if;
  return (select jsonb_build_object('titulo', x.acuerdo_titulo, 'texto', x.acuerdo_texto, 'version', coalesce(x.acuerdo_version_txt, x.acuerdo_version::text),
                   'nombre_legal', x.nombre_legal, 'firma', x.firma, 'firmado_en', x.firmado_en, 'huella', x.acuerdo_huella,
                   'con_imagen', coalesce(x.acuerdo_tipo, '') like '%imagen%',
                   'email', coalesce((select email from auth.users where id = x.usuario_id), (select email from equipo_solicitudes where id = x.solicitud_id)))
            from equipo_expedientes x where x.id = p_id and x.firmado_en is not null);
end $$;

-- La lista de Equipo dice también si lo firmado incluye la parte de imagen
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
    'expedientes', coalesce((select jsonb_object_agg(u.usuario_id, jsonb_build_object(
                               'acuerdo', (select jsonb_build_object('id', x.id, 'firmado_en', x.firmado_en, 'nombre_legal', x.nombre_legal,
                                                    'version', coalesce(x.acuerdo_version_txt, x.acuerdo_version::text),
                                                    'con_imagen', coalesce(x.acuerdo_tipo, '') like '%imagen%')
                                             from equipo_expedientes x where x.usuario_id = u.usuario_id and x.firmado_en is not null order by x.firmado_en desc limit 1),
                               'documentos', (select jsonb_build_object('id', x.id, 'creado_en', x.creado_en, 'archivos', x.archivos)
                                                from equipo_expedientes x where x.usuario_id = u.usuario_id and x.archivos <> '{}'::jsonb order by x.creado_en desc limit 1)))
                              from (select distinct usuario_id from equipo_expedientes where usuario_id is not null) u), '{}'::jsonb));
end $$;
