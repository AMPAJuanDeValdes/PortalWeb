// «Ver la web como esta familia» (Panel → Socios → ficha → solo superadmin).
//   POST { socioId, adultoId? } → { ok, token, exp, adulto: { id, nombre }, adultos: [{ id, nombre }] }
// Da un pase de 1 hora con la identidad de un adulto de esa familia y la marca
// vista_previa: la base de datos solo deja mirar (migracion-ver-como-familia.sql)
// y la página no llama a ninguna función de Netlify con ese pase.
// Necesita en Netlify la variable SUPABASE_JWT_SECRET (Supabase → Project
// Settings → API → JWT Secret).

const crypto = require('crypto');
const { createClient } = require('@supabase/supabase-js');
const { esSuperadmin, SOLO_SUPERADMIN } = require('./_lib/superadmin');

const json = (statusCode, obj) => ({ statusCode, body: JSON.stringify(obj) });
const b64url = (x) => Buffer.from(x).toString('base64').replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');

function firmar(claims, secreto) {
  const cab = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const cuerpo = b64url(JSON.stringify(claims));
  const firma = crypto.createHmac('sha256', secreto).update(cab + '.' + cuerpo).digest('base64')
    .replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `${cab}.${cuerpo}.${firma}`;
}

exports.handler = async (event) => {
  if (event.httpMethod !== 'POST') return { statusCode: 405, body: 'Método no permitido' };
  const secreto = process.env.SUPABASE_JWT_SECRET;
  if (!secreto) return json(500, { error: 'Falta la variable SUPABASE_JWT_SECRET en Netlify.' });
  const token = String(event.headers.authorization || event.headers.Authorization || '').replace(/^Bearer\s+/i, '');
  if (!token) return json(401, { error: 'Falta token de sesión' });
  const sb = createClient(process.env.SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY);
  const { data: u, error: uErr } = await sb.auth.getUser(token);
  if (uErr || !u?.user) return json(401, { error: 'Sesión no válida' });
  if (!(await esSuperadmin(sb, u.user.id))) return json(403, { error: SOLO_SUPERADMIN });

  let p;
  try { p = JSON.parse(event.body || '{}'); } catch { return json(400, { error: 'JSON no válido' }); }
  const { data: adultos, error } = await sb.from('adultos').select('id, nombre, apellidos, email, created_at')
    .eq('socio_id', String(p.socioId || '')).order('created_at');
  if (error) return json(500, { error: error.message });
  if (!adultos || !adultos.length) return json(404, { error: 'Esa familia no tiene adultos con cuenta.' });
  const a = adultos.find(x => x.id === String(p.adultoId || '')) || adultos[0];

  const ahora = Math.floor(Date.now() / 1000);
  const exp = ahora + 3600;
  const pase = firmar({
    aud: 'authenticated', role: 'authenticated', sub: a.id, email: a.email || '',
    iat: ahora, exp, iss: (process.env.SUPABASE_URL || '').replace(/\/$/, '') + '/auth/v1',
    vista_previa: true, vista_por: u.user.id
  }, secreto);
  const nombre = (x) => `${x.nombre} ${x.apellidos || ''}`.trim();
  return json(200, { ok: true, token: pase, exp, adulto: { id: a.id, nombre: nombre(a), email: a.email || '' },
    adultos: adultos.map(x => ({ id: x.id, nombre: nombre(x) })) });
};
