-- Segundo teléfono de una clienta: es la misma clienta con otro número.
-- Un número no puede estar en dos clientas (ni como principal ni como segundo).
-- Solo Dueña y Supervisor lo ponen, cambian o quitan. Los avisos siguen saliendo al teléfono principal.
alter table public.clientas add column if not exists telefono2 text;
create unique index if not exists clientas_telefono2_unico on public.clientas (telefono2)
  where telefono2 is not null and telefono2 <> '';

create or replace function public.clientas_telefonos()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare v_otra text;
begin
  new.telefono2 := nullif(regexp_replace(coalesce(new.telefono2, ''), '\D', '', 'g'), '');
  if tg_op = 'UPDATE' and new.telefono2 is not distinct from old.telefono2
     and new.telefono is not distinct from old.telefono then
    return new;
  end if;

  if tg_op = 'INSERT' and new.telefono2 is not null
     or tg_op = 'UPDATE' and new.telefono2 is distinct from old.telefono2 then
    if auth.uid() is not null and coalesce(mi_rol(), '') not in ('duena', 'supervisor') then
      raise exception 'Solo Dueña y Supervisor pueden poner o cambiar el segundo teléfono.';
    end if;
  end if;

  if new.telefono2 is not null then
    if length(new.telefono2) <> 10 then raise exception 'El segundo teléfono debe tener 10 dígitos.'; end if;
    if new.telefono2 = new.telefono then raise exception 'El segundo teléfono es igual al principal.'; end if;
    select trim(nombre || coalesce(' ' || apellidos, '')) into v_otra from clientas
     where id <> new.id and (telefono = new.telefono2 or telefono2 = new.telefono2) limit 1;
    if v_otra is not null then raise exception 'El teléfono % ya es de %.', new.telefono2, v_otra; end if;
  end if;

  if coalesce(new.telefono, '') <> '' then
    select trim(nombre || coalesce(' ' || apellidos, '')) into v_otra from clientas
     where id <> new.id and telefono2 = new.telefono limit 1;
    if v_otra is not null then raise exception 'El teléfono % ya es el segundo teléfono de %.', new.telefono, v_otra; end if;
  end if;
  return new;
end $$;

drop trigger if exists clientas_telefonos on public.clientas;
create trigger clientas_telefonos before insert or update of telefono, telefono2 on public.clientas
  for each row execute function public.clientas_telefonos();

-- Reconocer a la clienta cuando escribe o se liga con su segundo número (bot de WhatsApp, Pide DM y Agregar clienta)
do $$
declare f record; v_def text;
begin
  for f in select p.oid, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('bot_mensaje', 'live_clienta_agregar', 'live_dm_ligar') loop
    v_def := pg_get_functiondef(f.oid);
    if position('from clientas where telefono = v_tel;' in v_def) = 0 then
      raise exception 'No encontré la búsqueda por teléfono en %', f.proname;
    end if;
    execute replace(v_def, 'from clientas where telefono = v_tel;',
                    'from clientas where v_tel in (telefono, telefono2) order by (telefono = v_tel) desc nulls last limit 1;');
  end loop;
end $$;
