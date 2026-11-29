// Función programada (ver netlify.toml): cada 15 minutos mira si la
// familia con turno lleva más de 24 h sin aceptar la mochila. Si es así,
// sale de la lista, el turno pasa a la siguiente y se le manda el email.
// También manda el email a la familia con turno que todavía no lo haya recibido.
// A la familia que sale por no contestar se le explica por email.

const { createClient } = require('@supabase/supabase-js');
const { notificarNuevoTurno, registrarEmailMochila } = require('./_lib/mochila');
const { enviarEmail } = require('./_lib/email');

// Email a la familia que se ha quedado fuera por no aceptar a tiempo
async function avisarFuera(sb, e) {
  let a = [], nombre = '';
  if (e.tipo === 'socio') {
    const { data: ads } = await sb.from('adultos').select('nombre, email').eq('socio_id', e.socio_id).order('created_at');
    a = (ads || []).filter(x => x.email).map(x => x.email);
    nombre = (ads || []).map(x => x.nombre).join(' y ');
  } else if (e.email_contacto) { a = [e.email_contacto]; nombre = e.nombre_contacto || ''; }
  if (!a.length) return;
  const web = (process.env.SITE_URL || '').replace(/\/$/, '');
  const subject = 'Mochila Jugona Exploradora: os habéis quedado fuera de la lista';
  const text = `Hola${nombre ? ' ' + nombre : ''},\n\n` +
    `Os tocaba la Mochila Jugona Exploradora, pero no la habéis aceptado en las 24 horas que había de plazo, así que os habéis quedado fuera de la lista y el turno ha pasado a la siguiente familia.\n\n` +
    `Si queréis, podéis volver a apuntaros en la web:\n${web}/mochila.html\n\n`;
  try {
    await enviarEmail({ to: a.join(', '), subject, text });
    await registrarEmailMochila(sb, { colaId: e.id, socioId: e.socio_id, familia: e.tipo === 'socio' ? null : (e.nombre_contacto || '') + ' (no socia)', asunto: subject, a: a.join(', ') });
  } catch (err) {
    console.error('Mochila: no se pudo enviar el email de fuera de la lista:', err.message);
    await registrarEmailMochila(sb, { colaId: e.id, socioId: e.socio_id, familia: e.tipo === 'socio' ? null : (e.nombre_contacto || '') + ' (no socia)', asunto: subject, a: a.join(', '), error: err.message });
  }
}

exports.handler = async () => {
  const supabaseAdmin = createClient(process.env.SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY);
  // Quién lleva más de 24 h sin contestar (para avisarle si sale de la lista)
  const { data: vencida } = await supabaseAdmin.from('mochila_cola')
    .select('id, tipo, socio_id, nombre_contacto, email_contacto').eq('estado', 'asignada')
    .lt('notificado_en', new Date(Date.now() - 24 * 3600 * 1000).toISOString()).maybeSingle();
  const { data: idAviso, error } = await supabaseAdmin.rpc('mochila_caducar_turno');
  if (error) { console.error('Mochila: no se pudo revisar el turno:', error.message); return { statusCode: 500 }; }
  if (vencida) {
    const { data: sigue } = await supabaseAdmin.from('mochila_cola').select('id').eq('id', vencida.id).maybeSingle();
    if (!sigue) await avisarFuera(supabaseAdmin, vencida);
  }
  if (idAviso) await notificarNuevoTurno(supabaseAdmin, idAviso);
  // Por si alguien pasó el turno sin que saliera el email (o falló el envío)
  const { data: sinAviso } = await supabaseAdmin.from('mochila_cola')
    .select('id, notificado_en, aviso_enviado_en').eq('estado', 'asignada');
  for (const e of sinAviso || []) {
    if (e.id !== idAviso && (!e.aviso_enviado_en || new Date(e.aviso_enviado_en) < new Date(e.notificado_en))) {
      await notificarNuevoTurno(supabaseAdmin, e.id);
    }
  }
  return { statusCode: 200 };
};
