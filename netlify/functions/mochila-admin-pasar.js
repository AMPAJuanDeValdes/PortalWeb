// La cuenta principal (superadmin; lo comprueba la función SQL) pasa el turno de la familia que lo tiene sin aceptar a la siguiente
// que no lo haya pasado ya esa semana; a esa familia le llega el email.
// Si no queda nadie, esa semana no se la lleva nadie.

const { accionMochila } = require('./_lib/mochila');

exports.handler = (event) => accionMochila(event, 'mochila_admin_pasar_turno', { soloAdmin: true });
