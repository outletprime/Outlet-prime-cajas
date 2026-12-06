-- Registro del personal: cuando a alguien le falla la página de registro, queda anotado en qué paso
-- y con qué mensaje, para poder ayudarle sin depender de capturas de pantalla.
-- No guarda datos personales: solo el paso, el mensaje que vio y el tipo de celular.

create table if not exists public.equipo_registro_errores (
  id bigint generated always as identity primary key,
  solicitud_id uuid not null references public.equipo_solicitudes(id) on delete cascade,
  paso text,
  mensaje text,
  agente text,
  creado_en timestamptz not null default now()
);
create index if not exists equipo_registro_errores_solicitud on public.equipo_registro_errores (solicitud_id, creado_en desc);
alter table public.equipo_registro_errores enable row level security;
revoke all on table public.equipo_registro_errores from anon, authenticated;

drop policy if exists equipo_registro_errores_titular on public.equipo_registro_errores;
create policy equipo_registro_errores_titular on public.equipo_registro_errores
  for select to authenticated using (public.es_titular());
grant select on table public.equipo_registro_errores to authenticated;

-- La página de registro avisa de un tropiezo. Solo cuenta si el enlace existe; máximo 40 por invitación.
create or replace function public.equipo_invitacion_error(p_token text, p_paso text, p_mensaje text, p_agente text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{48}$' then return; end if;
  select id into v_id from equipo_solicitudes where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex');
  if v_id is null then return; end if;
  if (select count(*) from equipo_registro_errores where solicitud_id = v_id) >= 40 then return; end if;
  insert into equipo_registro_errores (solicitud_id, paso, mensaje, agente)
  values (v_id, left(coalesce(p_paso, ''), 40), left(coalesce(p_mensaje, ''), 300), left(coalesce(p_agente, ''), 200));
end $$;
revoke all on function public.equipo_invitacion_error(text, text, text, text) from public;
grant execute on function public.equipo_invitacion_error(text, text, text, text) to anon, authenticated, service_role;
