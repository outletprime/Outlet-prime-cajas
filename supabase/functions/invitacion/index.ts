// Invitaciones al equipo: la persona invitada crea su propia cuenta.
//
// - POST {"token","email","password"} → valida el enlace (un solo uso, 48 horas), crea la cuenta y la deja
//   "por autorizar". No le da ningún nivel: eso lo hace la titular al autorizar desde el panel.
//
// El registro público de cuentas sigue cerrado: sin un enlace vigente esta función no crea nada.
// La contraseña solo pasa de la página a Supabase Auth; no se guarda ni se anota en ningún otro lado.

import { createClient } from 'npm:@supabase/supabase-js@2.49.4';

const sb = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', {
  auth: { persistSession: false, autoRefreshToken: false },
});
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

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ ok: false, error: 'Método no permitido.' }, 405);

  let cuerpo: Record<string, unknown> = {};
  try { cuerpo = await req.json(); } catch { return falla('No se recibieron los datos.'); }
  const token = String(cuerpo.token ?? '').trim().toLowerCase();
  const email = String(cuerpo.email ?? '').trim().toLowerCase();
  const password = String(cuerpo.password ?? '');

  if (!/^[0-9a-f]{48}$/.test(token)) return falla('Este enlace no es válido.');
  if (email.length > 120 || !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return falla('Escribe un correo válido.');
  if (password.length < 8) return falla('La contraseña debe tener por lo menos 8 letras o números.');
  if (password.length > 72) return falla('La contraseña es demasiado larga (máximo 72).');

  // 1. Se aparta la invitación (si ya se usó o venció, aquí se detiene)
  const { data: id, error: e1 } = await sb.rpc('equipo_invitacion_reservar', { p_token: token });
  if (e1 || !id) return falla(limpio(e1) || 'Este enlace ya se usó o ya venció. Pide uno nuevo.');

  // 2. Se crea la cuenta (sin nivel: no puede ver nada todavía)
  const { data: creada, error: e2 } = await sb.auth.admin.createUser({ email, password, email_confirm: true });
  if (e2 || !creada?.user) {
    await sb.rpc('equipo_invitacion_soltar', { p_id: id });
    const m = String(e2?.message ?? '');
    if (/already|registered|exists/i.test(m)) return falla('Ese correo ya tiene una cuenta. Usa otro correo o avísale a quien te invitó.');
    if (/password/i.test(m)) return falla('Esa contraseña no se aceptó. Prueba con una más larga o menos común.');
    console.error('invitacion: no se pudo crear la cuenta', e2?.status, m);
    return falla('No se pudo crear la cuenta. Intenta de nuevo en un momento.');
  }

  // 3. Queda esperando a la titular y se le avisa a su celular
  const { error: e3 } = await sb.rpc('equipo_invitacion_completar', { p_id: id, p_usuario: creada.user.id, p_email: email });
  if (e3) {
    console.error('invitacion: no se pudo completar', e3.message);
    await sb.auth.admin.deleteUser(creada.user.id);
    await sb.rpc('equipo_invitacion_soltar', { p_id: id });
    return falla('No se pudo terminar el registro. Intenta de nuevo en un momento.');
  }
  // El aviso sale solo cada minuto; se pide de una vez para que llegue enseguida (si falla, no pasa nada)
  sb.functions.invoke('avisos', { body: {} }).catch(() => {});
  return json({ ok: true });
});
