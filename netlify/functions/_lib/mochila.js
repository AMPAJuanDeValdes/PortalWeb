// Utilidad compartida de la Mochila Jugona Exploradora: cuando una familia recibe el
// turno (la Junta pulsa «Asignar», otra familia pasa su turno,
// se desapunta o caduca a las 24 h), se le avisa por email para que
// entre en la web a aceptarla.
//
// Recibe SIEMPRE el cliente de Supabase con la SERVICE ROLE KEY, porque
// para socios necesita leer el email de OTRA familia (la que pasa a ser
// la nueva posición 1), algo que las políticas RLS no permiten al socio
// que disparó la acción.

const { enviarEmail, plantillaMochilaTurno } = require('./email');

// Apunta un email de la Mochila en el registro (Panel → Mochila → Registro).
// Si el registro falla, no pasa nada: el email ya está enviado (o no).
async function registrarEmailMochila(sb, { colaId = null, socioId = null, familia, asunto, a, error = null, quien = 'automatico' }) {
  try {
    let nombre = familia;
    if (!nombre && socioId) {
      const { data: s } = await sb.from('socios').select('numero_socio_completo, adultos(nombre, apellidos)').eq('id', socioId).maybeSingle();
      nombre = s ? [s.numero_socio_completo, (s.adultos || []).map(x => `${x.nombre} ${x.apellidos || ''}`.trim()).join(' y ')].filter(Boolean).join(' · ') : '';
    }
    await sb.from('mochila_registro').insert({ mochila_cola_id: colaId, socio_id: socioId, familia: nombre || a || 'Sin nombre',
      accion: error ? 'email_error' : 'email', detalle: (error ? 'No se pudo enviar el email «' : 'Email «') + asunto + '» a ' + a + (error ? ': ' + error : '.'), quien });
  } catch (e) { console.error('Mochila: no se pudo apuntar el email en el registro:', e.message); }
}

async function notificarNuevoTurno(supabaseAdmin, nuevoP1Id) {
  if (!nuevoP1Id) return;

  const { data: entrada, error } = await supabaseAdmin
    .from('mochila_cola')
    .select('tipo, socio_id, nombre_contacto, email_contacto, fecha_entrega, fecha_devolucion_prevista')
    .eq('id', nuevoP1Id)
    .single();
  if (error || !entrada) return;

  let nombre, email;
  if (entrada.tipo === 'socio') {
    const { data: adulto } = await supabaseAdmin
      .from('adultos')
      .select('nombre, email')
      .eq('socio_id', entrada.socio_id)
      .order('created_at')
      .limit(1)
      .single();
    if (!adulto) return;
    nombre = adulto.nombre;
    email = adulto.email;
  } else {
    nombre = entrada.nombre_contacto;
    email = entrada.email_contacto;
  }

  // El horario lo pone la Junta (mochila_config); si no se puede leer, el de siempre
  const { data: conf } = await supabaseAdmin.from('mochila_config').select('recogida_desde, recogida_hasta, devolucion_desde, devolucion_hasta').eq('id', 1).maybeSingle();
  const tramo = (d, h) => `de ${String(d).slice(0, 5)} a ${String(h).slice(0, 5)}`;
  const horario = conf && conf.recogida_desde
    ? { horaRecogida: tramo(conf.recogida_desde, conf.recogida_hasta), horaDevolucion: tramo(conf.devolucion_desde, conf.devolucion_hasta) } : {};
  // Si la Junta ha puesto otro horario para esos días, vale ese
  const tramoDia = async (fecha, tipo) => { if (!fecha) return null; const { data } = await supabaseAdmin.rpc('mochila_tramo', { p_fecha: fecha, p_tipo: tipo }); return data || null; };
  const hRec = await tramoDia(entrada.fecha_entrega, 'recogida');
  const hDev = await tramoDia(entrada.fecha_devolucion_prevista, 'devolucion');
  if (hRec) horario.horaRecogida = hRec;
  if (hDev) horario.horaDevolucion = hDev;
  const { subject, text } = plantillaMochilaTurno({ nombre, entrega: entrada.fecha_entrega, devolucion: entrada.fecha_devolucion_prevista, ...horario });
  // Si el correo falla, la acción sobre la cola YA se ha hecho: no debe
  // devolver error al usuario (antes, un fallo de SMTP hacía que
  // "Apuntarme" mostrara error aunque sí se hubiera apuntado).
  try {
    await enviarEmail({ to: email, subject, text });
    await supabaseAdmin.from('mochila_cola').update({ aviso_enviado_en: new Date().toISOString() }).eq('id', nuevoP1Id);
    await registrarEmailMochila(supabaseAdmin, { colaId: nuevoP1Id, socioId: entrada.socio_id, familia: entrada.tipo === 'socio' ? null : entrada.nombre_contacto + ' (no socia)', asunto: subject, a: email });
  } catch (e) {
    console.error('No se pudo enviar el aviso de la Mochila:', e.message);
    await registrarEmailMochila(supabaseAdmin, { colaId: nuevoP1Id, socioId: entrada.socio_id, familia: entrada.tipo === 'socio' ? null : entrada.nombre_contacto + ' (no socia)', asunto: subject, a: email, error: e.message });
  }
}

const { clienteUsuario } = require('./clientes');
const { createClient } = require('@supabase/supabase-js');

// Llama a una función SQL de la Mochila "como el usuario" (las funciones
// comprueban dentro quién es: la familia o la Junta) y, si devuelve el id
// de una familia que acaba de recibir el turno, le manda el email.
async function accionMochila(event, rpc, { soloAdmin = false, parametros = null } = {}) {
  const json = (statusCode, obj) => ({ statusCode, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(obj) });
  if (event.httpMethod !== 'POST') return { statusCode: 405, body: 'Método no permitido' };
  const authHeader = event.headers.authorization || event.headers.Authorization;
  if (!authHeader) return json(401, { error: 'Falta token de sesión' });
  const accessToken = authHeader.replace('Bearer ', '');
  const supabaseAdmin = createClient(process.env.SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY);
  const { data: userData, error: userError } = await supabaseAdmin.auth.getUser(accessToken);
  if (userError || !userData?.user) return json(401, { error: 'Sesión no válida' });
  if (soloAdmin) {
    const { data: quien } = await supabaseAdmin.from('adultos').select('role').eq('id', userData.user.id).single();
    if (!quien || quien.role !== 'admin') return json(403, { error: 'Solo la Junta puede hacer esto' });
  }
  let supabaseUser;
  try { supabaseUser = clienteUsuario(event, accessToken); }
  catch (e) { return json(500, { error: e.message }); }
  let cuerpo = {};
  try { cuerpo = event.body ? JSON.parse(event.body) : {}; } catch { return json(400, { error: 'JSON no válido' }); }
  const { data: idAviso, error } = parametros ? await supabaseUser.rpc(rpc, parametros(cuerpo)) : await supabaseUser.rpc(rpc);
  if (error) return json(400, { error: error.message });
  if (idAviso) await notificarNuevoTurno(supabaseAdmin, idAviso);
  return json(200, { ok: true, avisada: !!idAviso });
}

module.exports = { notificarNuevoTurno, accionMochila, registrarEmailMochila };
