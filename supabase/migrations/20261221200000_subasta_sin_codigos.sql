-- =====================================================================
-- En un live de subasta no se aparta por código: ni los comentarios de redes
-- (Facebook, TikTok, YouTube, Instagram) ni WhatsApp. Solo se compra pujando en la app.
-- La captura manual del equipo en el panel sigue funcionando.
-- Se agrega un solo renglón al inicio de live_apartar; el resto queda igual.
-- =====================================================================
do $$
declare d text; n text;
begin
  d := pg_get_functiondef('public.live_apartar(uuid,uuid,integer[],timestamptz,text,text)'::regprocedure);
  if position('LIVE_SUBASTA_SIN_CODIGOS' in d) > 0 then return; end if;
  if (length(d) - length(replace(d, 'select * into v_cfg from live_config limit 1;', ''))) / length('select * into v_cfg from live_config limit 1;') <> 1 then
    raise exception 'No se encontró (una sola vez) el renglón de live_apartar';
  end if;
  n := replace(d, 'select * into v_cfg from live_config limit 1;',
    'select * into v_cfg from live_config limit 1;
  -- LIVE_SUBASTA_SIN_CODIGOS: en un live de subasta solo se compra pujando en la app
  if coalesce(p_origen, '''') <> ''manual'' and exists (select 1 from lives where id = p_live and modo = ''subasta'') then
    p_nums := ''{}'';
  end if;');
  execute n;
end $$;
