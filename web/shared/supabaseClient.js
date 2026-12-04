// Número de socio tal como se muestra en todas partes: 2027.0300.0042
function numeroSocioBonito(n) {
  n = String(n || '');
  return /^\d{12}$/.test(n) ? n.slice(0, 4) + '.' + n.slice(4, 8) + '.' + n.slice(8) : n;
}

// Abre en otra pestaña algo que hay que pedir antes (un enlace firmado, un
// PDF generado...). La pestaña se abre en el mismo clic y luego se rellena:
// si se abriera después de esperar, el iPhone (Safari) la bloquearía.
async function abrirEnPestana(obtenerUrl) {
  const w = window.open('', '_blank');
  try {
    const url = await obtenerUrl();
    if (w) w.location.href = url; else location.href = url;
  } catch (e) {
    if (w) w.close();
    throw e;
  }
}

// Enlace temporal (firmado) a un archivo privado de Storage. Admite la ruta
// dentro del bucket o una URL antigua de ese bucket (pública o firmada).
async function urlArchivo(bucket, ruta, segundos = 600) {
  if (!ruta) throw new Error('No hay archivo.');
  let camino = String(ruta);
  const m = camino.match(new RegExp('/storage/v1/object/(?:public|sign|authenticated)/' + bucket + '/([^?]+)'));
  if (m) camino = decodeURIComponent(m[1]);
  else if (/^https?:/.test(camino)) return camino;   // enlace de otro sitio: tal cual
  const { data, error } = await sb.storage.from(bucket).createSignedUrl(camino, segundos);
  if (error || !data) throw new Error('No se pudo abrir el archivo' + (error ? ': ' + error.message : '.'));
  return data.signedUrl;
}

// Carga shared/config.js por su cuenta (síncrono), así ninguna página
// necesita incluir esa etiqueta por separado — solo esta.
(function cargarConfig() {
  const xhr = new XMLHttpRequest();
  xhr.open('GET', 'shared/config.js', false); // false = síncrono
  xhr.send(null);
  if (xhr.status === 200) {
    (0, eval)(xhr.responseText); // ejecuta en el ámbito global
  } else {
    console.error('No se pudo cargar shared/config.js (¿existe el archivo?)');
  }
})();

// «Ver la web como esta familia» (ver-como.html, solo superadmin): dentro de su
// recuadro, la página usa el pase de la familia (guardado en esta pestaña) en
// vez de la sesión de quien mira. Solo se puede mirar: la base de datos no deja
// cambiar nada con ese pase y aquí no se llama a ninguna función de Netlify.
const VISTA_FAMILIA = (function () {
  try {
    if (window.top === window) return null;
    const v = JSON.parse(sessionStorage.getItem('vistaFamilia') || 'null');
    return v && v.token && v.exp * 1000 > Date.now() ? v : null;
  } catch (e) { return null; }
})();
const sb = VISTA_FAMILIA
  ? window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      global: { headers: { Authorization: 'Bearer ' + VISTA_FAMILIA.token } },
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false, storageKey: 'vista-familia' }
    })
  : window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
if (VISTA_FAMILIA) {
  const fetchOriginal = window.fetch.bind(window);
  window.fetch = (url, opts) => /\/\.netlify\/functions\//.test(String(url && url.url || url))
    ? Promise.resolve(new Response(JSON.stringify({ error: 'Vista de la familia: aquí solo se puede mirar, no cambiar nada.' }), { status: 403, headers: { 'Content-Type': 'application/json' } }))
    : fetchOriginal(url, opts);
  sb.auth.signOut = async () => ({ error: null });
}

// Horas siempre en 24 horas en todos los campos de hora (shared/hora24.js)
(function () {
  if (document.querySelector('script[src$="shared/hora24.js"]')) return;
  const s = document.createElement('script');
  s.src = 'shared/hora24.js';
  document.head.appendChild(s);
})();

async function getSession() {
  if (VISTA_FAMILIA) return { access_token: VISTA_FAMILIA.token, user: { id: VISTA_FAMILIA.adulto.id, email: VISTA_FAMILIA.adulto.email || '' } };
  const { data } = await sb.auth.getSession();
  return data.session || null;
}

// Fila del adulto autenticado (login individual)
async function getAdulto() {
  const session = await getSession();
  if (!session) return null;
  const { data, error } = await sb
    .from('adultos')
    .select('*')
    .eq('id', session.user.id)
    .single();
  if (error) return null;
  return data;
}

// Fila del socio (cuenta familiar) al que pertenece el adulto
async function getSocio(socioId) {
  const { data, error } = await sb
    .from('socios')
    .select('*')
    .eq('id', socioId)
    .single();
  if (error) return null;
  return data;
}

// Redirige según el estado de la cuenta. Devuelve true si el estado es
// 'activa' (puede continuar), false si ya ha redirigido a otro sitio.
function redirigirPorEstado(socio) {
  if (!socio) return true;
  const destinos = {
    recien_creada: 'estado-recien-creada.html',
    falta_pago: 'reactivar-cuenta.html?motivo=falta_pago',
    baja: 'reactivar-cuenta.html?motivo=baja'
  };
  if (socio.estado === 'activa') return true;
  const destino = destinos[socio.estado];
  if (destino) window.location.href = destino;
  return false;
}

// login.html?volver=<esta página>#<ancla>: tras entrar se vuelve aquí (por
// ejemplo, desde el enlace de una circular a eventos.html#ev-…)
function urlLoginVolviendo() {
  let pagina = (window.location.pathname.split('/').pop() || '');
  if (pagina && !/\.html$/i.test(pagina)) pagina += '.html';   // Netlify sirve /eventos como eventos.html
  const volver = pagina + (/^#[\w-]*$/.test(window.location.hash) ? window.location.hash : '');
  return /^[a-z0-9-]+\.html(#[\w-]*)?$/i.test(volver) && !/^(login|index|dashboard)\.html$/i.test(pagina)
    ? 'login.html?volver=' + encodeURIComponent(volver) : 'login.html';
}

// Llamar al principio de cada página que requiera sesión iniciada.
async function requireAuth() {
  const session = await getSession();
  if (!session) {
    window.location.href = urlLoginVolviendo();
    return null;
  }
  const adulto = await getAdulto();
  if (!adulto) {
    await sb.auth.signOut();
    window.location.href = 'login.html';
    return null;
  }
  // (con o sin ".html": Netlify puede servir las páginas como /cambiar-clave)
  if (adulto.force_password_change && !/\/cambiar-clave(\.html)?$/.test(window.location.pathname)) {
    window.location.href = 'cambiar-clave.html';
    return null;
  }
  const socio = await getSocio(adulto.socio_id);
  // Cuenta dada de baja o pendiente de pago: nunca se entra al portal
  // (antes, quien recuperaba la contraseña de una cuenta de baja llegaba
  // a un Inicio en blanco). Se cierra la sesión y se le ofrece reactivar.
  if (!socio || socio.estado === 'baja' || socio.estado === 'falta_pago') {
    await sb.auth.signOut();
    window.location.href = socio
      ? 'reactivar-cuenta.html?motivo=' + socio.estado + '&email=' + encodeURIComponent(adulto.email || '')
      : 'login.html';
    return null;
  }
  const estadoOk = /\/estado-[^/]+$/.test(window.location.pathname) || redirigirPorEstado(socio);
  if (!estadoOk) return null;
  // Eligió domiciliación y no ha firmado la orden SEPA: tiene que firmarla
  // (o pasar a transferencia) en Mis datos antes de seguir. A la Junta no se
  // la bloquea (tiene que poder usar el panel); lo ve en Mis datos.
  if (socio.sepa_pendiente && adulto.role !== 'admin' && !/\/(mis-datos|cambiar-clave|estado-[^/]+)(\.html)?$/.test(window.location.pathname)) {
    window.location.href = 'mis-datos.html';
    return null;
  }

  return { session, adulto, socio };
}

// Llamar al principio de cada página exclusiva de administradores.
async function requireAdmin() {
  const ctx = await requireAuth();
  if (!ctx) return null;
  if (!ctx.adulto || ctx.adulto.role !== 'admin') {
    window.location.href = 'dashboard.html';
    return null;
  }
  // Superadmin: la cuenta principal (socio 0000). Lo que solo puede hacer él
  // lleva la clase «solo-super» y la Junta no lo ve (la base de datos y las
  // funciones lo impiden igualmente)
  try { const { data } = await sb.rpc('es_admin_principal'); ctx.esSuperadmin = data === true; } catch (e) { ctx.esSuperadmin = false; }
  document.body.classList.toggle('superadmin', ctx.esSuperadmin);
  return ctx;
}

async function signOut() {
  await sb.auth.signOut();
  window.location.href = 'login.html';
}

// Calcula la edad a partir de una fecha de nacimiento (para elegibilidad por edad)
function calcularEdad(fechaNacimiento) {
  if (!fechaNacimiento) return null;
  const hoy = new Date();
  const nac = new Date(fechaNacimiento);
  let edad = hoy.getFullYear() - nac.getFullYear();
  const m = hoy.getMonth() - nac.getMonth();
  if (m < 0 || (m === 0 && hoy.getDate() < nac.getDate())) edad--;
  return edad;
}

// Horario de un evento: «a las 18:00» o, con hora de fin, «de 18:00 a 20:00»
function horarioEvento(ev) {
  if (!ev || !ev.fecha) return '';
  const h = (x) => new Date(x).toLocaleTimeString('es-ES', { hour: '2-digit', minute: '2-digit' });
  return ev.fecha_fin ? `de ${h(ev.fecha)} a ${h(ev.fecha_fin)}` : `a las ${h(ev.fecha)}`;
}
// Texto para elegir un evento en un desplegable: título, día y hora, para
// distinguir dos eventos con el mismo nombre. Ya escapado para HTML.
function opcionEvento(ev) {
  const esc = (t) => String(t ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  if (!ev.fecha) return esc(ev.titulo) + ' (sin fecha)';
  const dia = new Date(ev.fecha).toLocaleDateString('es-ES', { weekday: 'short', day: 'numeric', month: 'short', year: 'numeric' });
  return esc(ev.titulo) + ' · ' + esc(dia) + ' ' + esc(horarioEvento(ev));
}
// Cuándo ha terminado: a la hora de fin o, si no tiene, 3 horas después de empezar
function finEvento(ev) {
  if (!ev || !ev.fecha) return null;
  return ev.fecha_fin ? new Date(ev.fecha_fin) : new Date(new Date(ev.fecha).getTime() + 3 * 3600e3);
}
