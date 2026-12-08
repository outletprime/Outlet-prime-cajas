-- El agente de la Mac avisa al celular de las dueñas cuando Restream no arranca o no se apaga.
create or replace function public.agente_avisar(p_titulo text, p_cuerpo text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not es_del_equipo() then raise exception 'Tu cuenta todavía no tiene nivel de acceso.'; end if;
  insert into avisos (tipo, clave, titulo, cuerpo, url, para_rol)
  values ('agente', 'agente:' || md5(coalesce(p_titulo, '')) || ':' || to_char(now(), 'YYYYMMDDHH24MI'),
          left(coalesce(p_titulo, 'Aviso del agente'), 120), left(coalesce(p_cuerpo, ''), 400), 'live.html#vivo', 'duena')
  on conflict (clave) do nothing;
end $$;
revoke all on function public.agente_avisar(text, text) from public, anon;
grant execute on function public.agente_avisar(text, text) to authenticated;
