// Invitaciones al equipo: la persona invitada crea su propia cuenta y, si se le pide, firma el acuerdo
// de uso de imagen y sube su identificación y su comprobante de domicilio.
//
// - POST {"accion":"preparar","token","archivos":[{"clave","tipo"}]} → permisos de un solo uso para subir
//   cada documento al almacén privado "expedientes" (solo si la invitación pide documentos y sigue vigente).
// - POST {"token","email","password","acuerdo":{nombre_legal,firma,acepta,mayor_edad},"redes":{tiktok,…},"disponibilidad":{lun:[11,17],…}} → valida el enlace
//   (un solo uso, 48 horas), revisa que estén los documentos y la firma, crea la cuenta y la deja
//   "por autorizar". No le da ningún nivel: eso lo hace la titular al autorizar desde el panel.
//   Si el enlace es para alguien que ya tiene cuenta, no pide correo ni contraseña.
//
// El registro público de cuentas sigue cerrado: sin un enlace vigente esta función no hace nada.
// La contraseña solo pasa de la página a Supabase Auth; no se guarda ni se anota en ningún otro lado.

import { createClient } from 'npm:@supabase/supabase-js@2.49.4';

const sb = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', {
  auth: { persistSession: false, autoRefreshToken: false },
});
const ALMACEN = 'expedientes';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (cuerpo: unknown, status = 200) =>
  new Response(JSON.stringify(cuerpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
// Los errores "esperados" se contestan con 200 y ok:false para que la página pueda mostrar el mensaje
const falla = (error: string) => json({ ok: false, error });
const limpio = (m: unknown) => String((m as { message?: string })?.message ?? m ?? '').replace(/^.*?:\s*(?=[A-ZÁÉÍÓÚ¡])/, '');

const CLAVES = ['id_frente', 'id_reverso', 'comprobante'];
const EXT: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'application/pdf': 'pdf' };
type Info = { id: string; pide_documentos: boolean; pide_acuerdo: boolean; pide_redes?: boolean; para_usuario: string | null; email: string | null };
const REDES = ['tiktok', 'facebook', 'instagram', 'youtube', 'otra'];

// Documentos que ya están en el almacén para esta invitación: { id_frente: 'ruta', ... }
async function documentos(id: string) {
  const { data, error } = await sb.storage.from(ALMACEN).list(id, { limit: 20 });
  if (error) throw error;
  const mapa: Record<string, string> = {};
  for (const f of data ?? []) {
    const clave = f.name.replace(/\.[a-z]+$/, '');
    if (CLAVES.includes(clave)) mapa[clave] = `${id}/${f.name}`;
  }
  return mapa;
}

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ ok: false, error: 'Método no permitido.' }, 405);

  let cuerpo: Record<string, unknown> = {};
  try { cuerpo = await req.json(); } catch { return falla('No se recibieron los datos.'); }
  const token = String(cuerpo.token ?? '').trim().toLowerCase();
  if (!/^[0-9a-f]{48}$/.test(token)) return falla('Este enlace no es válido.');

  const { data: infoDato, error: e0 } = await sb.rpc('equipo_invitacion_info', { p_token: token });
  if (e0 || !infoDato) return falla(limpio(e0) || 'Este enlace ya se usó o ya venció. Pide uno nuevo.');
  const info = infoDato as Info;

  // ---------- Permisos para subir los documentos ----------
  if (cuerpo.accion === 'preparar') {
    if (!info.pide_documentos) return falla('Esta invitación no pide documentos.');
    const pedidos = Array.isArray(cuerpo.archivos) ? cuerpo.archivos as { clave?: string; tipo?: string }[] : [];
    if (!pedidos.length || pedidos.length > CLAVES.length) return falla('Elige los documentos que vas a subir.');
    const yaHay = await documentos(info.id);
    const subidas: { clave: string; ruta: string; permiso: string }[] = [];
    for (const p of pedidos) {
      const clave = String(p.clave ?? ''), ext = EXT[String(p.tipo ?? '')];
      if (!CLAVES.includes(clave) || !ext) return falla('Solo se aceptan fotos (JPG o PNG) o archivos PDF.');
      // Si ya había subido ese documento con otro formato, se quita el anterior para que quede uno solo
      if (yaHay[clave] && yaHay[clave] !== `${info.id}/${clave}.${ext}`) await sb.storage.from(ALMACEN).remove([yaHay[clave]]);
      const ruta = `${info.id}/${clave}.${ext}`;
      const { data, error } = await sb.storage.from(ALMACEN).createSignedUploadUrl(ruta, { upsert: true });
      if (error || !data) { console.error('invitacion: permiso de subida', error?.message); return falla('No se pudo preparar la subida. Intenta de nuevo.'); }
      subidas.push({ clave, ruta, permiso: data.token });
    }
    return json({ ok: true, subidas });
  }

  // ---------- Crear la cuenta / entregar el expediente ----------
  const nueva = !info.para_usuario;
  const email = String(cuerpo.email ?? '').trim().toLowerCase();
  const password = String(cuerpo.password ?? '');
  if (nueva) {
    if (email.length > 120 || !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return falla('Escribe un correo válido.');
    if (password.length < 8) return falla('La contraseña debe tener por lo menos 8 letras o números.');
    if (password.length > 72) return falla('La contraseña es demasiado larga (máximo 72).');
  }
  const ac = (cuerpo.acuerdo ?? {}) as { nombre_legal?: string; firma?: string; acepta?: boolean; mayor_edad?: boolean };
  if (info.pide_acuerdo) {
    if (ac.acepta !== true) return falla('Para continuar tienes que aceptar el acuerdo.');
    if (ac.mayor_edad !== true) return falla('Para continuar tienes que confirmar que eres mayor de edad.');
    if (String(ac.nombre_legal ?? '').trim().length < 5) return falla('Escribe tu nombre completo, como aparece en tu identificación.');
    if (!/^data:image\/png;base64,/.test(String(ac.firma ?? '')) || String(ac.firma).length < 800) return falla('Falta tu firma.');
    if (String(ac.firma).length > 400000) return falla('La firma no se pudo leer. Bórrala y vuelve a firmar.');
  }
  // Redes de la host: solo usuario o enlace del perfil (nunca contraseñas). Una página anterior puede no mandarlas.
  let redes: Record<string, string> | null = null;
  if (info.pide_redes && cuerpo.redes && typeof cuerpo.redes === 'object') {
    redes = {};
    for (const k of REDES) {
      const v = String((cuerpo.redes as Record<string, unknown>)[k] ?? '').trim().slice(0, 200);
      if (v) redes[k] = v;
    }
    if (!Object.keys(redes).length) return falla('Escribe por lo menos una de tus redes sociales.');
  }
  // Días y horarios en que la host puede transmitir: { lun: [11, 17], ... } (la base valida los bloques)
  const disponibilidad = info.pide_redes && cuerpo.disponibilidad && typeof cuerpo.disponibilidad === 'object'
    ? cuerpo.disponibilidad as Record<string, unknown> : null;
  if (disponibilidad && !Object.values(disponibilidad).some(v => Array.isArray(v) && v.length)) {
    return falla('Marca por lo menos un horario en el que puedas transmitir.');
  }
  let archivos: Record<string, string> = {};
  if (info.pide_documentos) {
    try { archivos = await documentos(info.id); } catch (e) { console.error('invitacion: listar', String(e)); return falla('No se pudieron revisar tus documentos. Intenta de nuevo.'); }
    if (!archivos.id_frente) return falla('Falta la foto de tu identificación.');
    if (!archivos.comprobante) return falla('Falta tu comprobante de domicilio.');
  }

  // 1. Se aparta la invitación (si ya se usó o venció, aquí se detiene)
  const { data: id, error: e1 } = await sb.rpc('equipo_invitacion_reservar', { p_token: token });
  if (e1 || !id) return falla(limpio(e1) || 'Este enlace ya se usó o ya venció. Pide uno nuevo.');

  // 2. Se crea la cuenta (sin nivel: no puede ver nada todavía), salvo que ya la tenga
  let usuario = info.para_usuario;
  let creada = false;
  if (nueva) {
    const { data, error: e2 } = await sb.auth.admin.createUser({ email, password, email_confirm: true });
    if (e2 || !data?.user) {
      await sb.rpc('equipo_invitacion_soltar', { p_id: id });
      const m = String(e2?.message ?? '');
      if (/already|registered|exists/i.test(m)) return falla('Ese correo ya tiene una cuenta. Usa otro correo o avísale a quien te invitó.');
      if (/password/i.test(m)) return falla('Esa contraseña no se aceptó. Prueba con una más larga o menos común.');
      console.error('invitacion: no se pudo crear la cuenta', e2?.status, m);
      return falla('No se pudo crear la cuenta. Intenta de nuevo en un momento.');
    }
    usuario = data.user.id;
    creada = true;
  }
  const deshacer = async () => {
    if (creada && usuario) await sb.auth.admin.deleteUser(usuario);
    await sb.rpc('equipo_invitacion_soltar', { p_id: id });
  };

  // 3. Se guarda lo que entregó (firma del acuerdo vigente y dónde quedaron sus documentos)
  if (info.pide_acuerdo || info.pide_documentos || redes || disponibilidad) {
    const { error: e3 } = await sb.rpc('equipo_expediente_guardar', {
      p_solicitud: id, p_usuario: usuario, p_nombre_legal: info.pide_acuerdo ? String(ac.nombre_legal ?? '') : null,
      p_firma: info.pide_acuerdo ? String(ac.firma ?? '') : null,
      p_ip: (req.headers.get('x-forwarded-for') ?? '').split(',')[0].trim() || null,
      p_agente: req.headers.get('user-agent'), p_archivos: archivos, p_redes: redes, p_disponibilidad: disponibilidad,
    });
    if (e3) { console.error('invitacion: expediente', e3.message); await deshacer(); return falla(limpio(e3) || 'No se pudo guardar tu expediente. Intenta de nuevo.'); }
  }

  // 4. Queda esperando a la titular (o, si ya tenía cuenta, solo se le avisa)
  const { error: e4 } = await sb.rpc('equipo_invitacion_completar', { p_id: id, p_usuario: usuario, p_email: nueva ? email : info.email });
  if (e4) {
    console.error('invitacion: no se pudo completar', e4.message);
    await deshacer();
    return falla('No se pudo terminar el registro. Intenta de nuevo en un momento.');
  }
  // El aviso sale solo cada minuto; se pide de una vez para que llegue enseguida (si falla, no pasa nada)
  sb.functions.invoke('avisos', { body: {} }).catch(() => {});
  return json({ ok: true, nueva });
});
