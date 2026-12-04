-- =====================================================================
-- Disponibilidad de las hosts, sin horarios fijos: cada host elige en un calendario a qué hora
-- quiere empezar. Reglas: cada transmisión dura 2 horas y entre una y otra hay 1 hora libre,
-- así que en un mismo día dos inicios deben estar separados por lo menos 3 horas.
--  · Se guarda igual: { "lun": [11, 17], ... } con la hora en que empieza cada transmisión (6 a 22).
--  · Si llegan inicios que se enciman, se conserva el más temprano y se descartan los que chocan.
-- =====================================================================

create or replace function public.equipo_disponibilidad_limpia(p jsonb) returns jsonb
language plpgsql immutable as $$
declare dia text; r jsonb := '{}'::jsonb; h integer; ult integer; arr jsonb;
begin
  if p is null or jsonb_typeof(p) <> 'object' then return r; end if;
  foreach dia in array array['lun', 'mar', 'mie', 'jue', 'vie', 'sab', 'dom'] loop
    arr := '[]'::jsonb; ult := null;
    if jsonb_typeof(p -> dia) = 'array' then
      for h in select distinct (x)::integer from jsonb_array_elements_text(p -> dia) x
                where x ~ '^[0-9]{1,2}$' and (x)::integer between 6 and 22 order by 1 loop
        if ult is null or h >= ult + 3 then arr := arr || to_jsonb(h); ult := h; end if;
      end loop;
    end if;
    if jsonb_array_length(arr) > 0 then r := r || jsonb_build_object(dia, arr); end if;
  end loop;
  return r;
end $$;

-- La página recibe las reglas del calendario (desde/hasta qué hora se puede empezar, duración y descanso)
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
    'horario', case when s.rol = 'presentadora' then jsonb_build_object('desde', 6, 'hasta', 22, 'dura', 2, 'descanso', 1) end,
    'disponibilidad', case when s.rol = 'presentadora' and s.para_usuario is not null then (select disponibilidad from equipo where usuario_id = s.para_usuario) end,
    'acuerdo', case when s.pide_acuerdo then equipo_acuerdo_para(s.rol) end);
end $$;

drop function if exists public.equipo_bloques();
