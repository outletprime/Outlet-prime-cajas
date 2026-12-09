-- El Supervisor elige la paquetería de la guía y le manda la cotización a la clienta (antes solo una Dueña).
-- La compra se abre al Supervisor en la función "skydrop".
do $$
declare f record; v_def text; v_viejo text;
begin
  for f in select p.oid, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('envio_elegir', 'envio_compartida') loop
    v_def := pg_get_functiondef(f.oid);
    v_viejo := case f.proname when 'envio_elegir' then 'if not es_duena() then raise exception ''Solo una Dueña elige la paquetería.'';'
                              else 'if not es_duena() then raise exception ''Solo una Dueña comparte la cotización.'';' end;
    if position(v_viejo in v_def) = 0 then raise exception 'No encontré el permiso en %', f.proname; end if;
    execute replace(v_def, v_viejo, 'if not (es_duena() or es_supervisor()) then raise exception ''Solo el Supervisor o una Dueña eligen la paquetería y mandan la cotización.'';');
  end loop;
end $$;
