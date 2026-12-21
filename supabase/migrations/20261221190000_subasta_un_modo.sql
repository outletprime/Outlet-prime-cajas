-- =====================================================================
-- Un live es de precio fijo O de subasta, nunca de los dos.
-- El modo se elige al empezar el live: en cuanto hay una prenda apartada a precio fijo
-- ya no se puede pasar a subasta, y en cuanto hubo una subasta ya no se puede pasar a precio fijo.
-- En un live de subasta la app no aparta a precio fijo.
-- =====================================================================

create or replace function public.subasta_live_bloqueado(p_live uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from live_subastas where live_id = p_live)
      or exists (select 1 from live_apartados where live_id = p_live and coalesce(origen, '') <> 'subasta'
                  and estado in ('apartada', 'pagada', 'espera'))
$$;
revoke all on function public.subasta_live_bloqueado(uuid) from public, anon, authenticated;

create or replace function public.live_modo(p_modo text) returns text
language plpgsql security definer set search_path = public as $$
declare l lives;
begin
  if not subasta_puede() then raise exception 'Tu nivel de acceso no permite cambiar el modo del live.'; end if;
  if p_modo not in ('fijo', 'subasta') then raise exception 'Modo no válido.'; end if;
  select * into l from lives where estado = 'activo' and tipo = 'redes' order by iniciado_en desc limit 1 for update;
  if not found then raise exception 'No hay un live en curso.'; end if;
  if p_modo = l.modo then return p_modo; end if;
  if subasta_live_bloqueado(l.id) then
    raise exception '%', case when l.modo = 'subasta' then 'Este live ya es de subasta. No se puede cambiar a precio fijo.'
      else 'Este live ya es de precio fijo: ya tiene prendas apartadas. La subasta se elige al empezar el live.' end;
  end if;
  update lives set modo = p_modo where id = l.id;
  return p_modo;
end $$;

-- Ajustes puntuales a funciones ya instaladas (se reemplaza solo el renglón indicado)
do $$
declare d text; n text;
begin
  d := pg_get_functiondef('public.subasta_abrir(text,text)'::regprocedure);
  n := replace(replace(d, 'perform subasta_vencer(l.id);',
    'if l.modo <> ''subasta'' then raise exception ''Este live es de precio fijo. Para subastar, elige Subasta al empezar el live.''; end if;
  perform subasta_vencer(l.id);'), 'update lives set modo = ''subasta'' where id = l.id;', '');
  if n = d then raise exception 'No se encontró el renglón de subasta_abrir'; end if;
  execute n;

  d := pg_get_functiondef('public.subasta_estado()'::regprocedure);
  n := replace(d, '''modo'', l.modo, ''subasta'', subasta_json(s),', '''modo'', l.modo, ''bloqueado'', subasta_live_bloqueado(l.id), ''subasta'', subasta_json(s),');
  if n = d then raise exception 'No se encontró el renglón de subasta_estado'; end if;
  execute n;

  d := pg_get_functiondef('public.vip_quiero(text,text)'::regprocedure);
  n := replace(d, 'if not found then return jsonb_build_object(''resultado'', ''sin_live''); end if;',
    'if not found then return jsonb_build_object(''resultado'', ''sin_live''); end if;
  if v_live.modo = ''subasta'' then return jsonb_build_object(''resultado'', ''subasta''); end if;');
  if n = d then raise exception 'No se encontró el renglón de vip_quiero'; end if;
  execute n;
end $$;
