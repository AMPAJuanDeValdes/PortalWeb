-- ============================================================
-- PORTAL AMPA — ESQUEMA V2 (reconstrucción completa)
-- Refleja el documento "Modelo de datos consolidado" (15 secciones).
-- Pensado para un proyecto Supabase NUEVO o reseteado por completo:
-- el cambio de fondo (login por adulto, no por cuenta) hace inviable
-- una migración segura en caliente desde el esquema anterior.
-- ============================================================

-- Las funciones se crean antes que algunas tablas que usan: que no se
-- comprueben hasta ejecutarse (igual que hace pg_dump)
set check_function_bodies = off;

create extension if not exists "pgcrypto";

-- ------------------------------------------------------------
-- FUNCIONES AUXILIARES (evitan recursión infinita en RLS)
-- ------------------------------------------------------------
create or replace function is_admin()
returns boolean language sql security definer set search_path = public stable
as $$
  select exists (select 1 from adultos where id = auth.uid() and role = 'admin');
$$;

create or replace function mi_socio_id()
returns uuid language sql security definer set search_path = public stable
as $$
  select socio_id from adultos where id = auth.uid();
$$;

-- ------------------------------------------------------------
-- 1. SOCIOS (cuenta familiar — sin nombre propio, solo el número)
-- ------------------------------------------------------------
create table if not exists socios (
  id uuid primary key default gen_random_uuid(),
  anio_ultima_cuota integer not null,
  codigo_asociacion text not null default '0300',
  numero_secuencial text check (numero_secuencial ~ '^[0-9]{4}$'),
  numero_socio_completo text generated always as (
    case when numero_secuencial is not null
      then lpad(anio_ultima_cuota::text, 4, '0') || codigo_asociacion || numero_secuencial
    end
  ) stored,
  estado text not null default 'recien_creada'
    check (estado in ('activa','recien_creada','falta_pago','baja')),
  forma_pago text check (forma_pago in ('Transferencia','Domiciliación Bancaria')),
  iban text,
  created_at timestamptz not null default now()
);

create unique index if not exists socios_numero_socio_completo_idx
  on socios (numero_socio_completo) where numero_socio_completo is not null;

alter table socios enable row level security;

create policy "adultos ven su propio socio" on socios for select
  using (id = mi_socio_id());

create policy "adultos actualizan su propio socio" on socios for update
  using (id = mi_socio_id());

create policy "admins ven todos los socios" on socios for select
  using (is_admin());

create policy "admins actualizan cualquier socio" on socios for update
  using (is_admin());

create policy "admins crean socios" on socios for insert
  with check (is_admin());

-- El alta autoservicio también necesita poder crear su propia fila de
-- socio (estado recien_creada) antes de que exista sesión con socio_id,
-- así que se permite inserción pública controlada:
create policy "autoservicio crea su propio socio" on socios for insert
  with check (estado = 'recien_creada' and numero_secuencial is null);

-- ------------------------------------------------------------
-- 2. ADULTOS (1 o 2 por socio, login individual)
-- ------------------------------------------------------------
create table if not exists adultos (
  id uuid primary key references auth.users(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  nombre text not null,
  apellidos text not null,
  es_pasaporte boolean not null default false,
  dni_nie text not null,
  sexo text check (sexo in ('Masculino','Femenino','Otro')),
  email text not null,
  direccion text not null,
  ciudad text not null,
  provincia text not null,
  codigo_postal text not null,
  telefono_fijo text,
  movil text,
  relacion_alumnos text,
  role text not null default 'socio' check (role in ('socio','admin')),
  force_password_change boolean not null default true,
  created_at timestamptz not null default now()
);

alter table adultos enable row level security;

create policy "adultos ven su propia fila" on adultos for select
  using (id = auth.uid());

create policy "adultos ven a su pareja del mismo socio" on adultos for select
  using (socio_id = mi_socio_id());

create policy "adultos actualizan su propia fila" on adultos for update
  using (id = auth.uid());

create policy "admins ven todos los adultos" on adultos for select
  using (is_admin());

create policy "admins actualizan cualquier adulto" on adultos for update
  using (is_admin());

create policy "admins crean adultos" on adultos for insert
  with check (is_admin());

create policy "autoservicio crea su propio adulto" on adultos for insert
  with check (id = auth.uid());

-- ------------------------------------------------------------
-- 3. ALUMNOS
-- ------------------------------------------------------------
create table if not exists alumnos (
  id uuid primary key default gen_random_uuid(),
  socio_id uuid not null references socios(id) on delete cascade,
  nombre text not null,
  apellidos text not null,
  fecha_nacimiento date,
  sexo text check (sexo in ('Masculino','Femenino','Otro')),
  etapa text not null check (etapa in ('Infantil','Primaria','ESO','Bachillerato')),
  curso text not null,
  aula text check (aula in ('A','B','C','D')),
  verificado boolean not null default false,
  created_at timestamptz not null default now()
);

alter table alumnos enable row level security;

create policy "socios gestionan sus alumnos" on alumnos for all
  using (socio_id = mi_socio_id())
  with check (socio_id = mi_socio_id());

create policy "admins ven y gestionan todos los alumnos" on alumnos for all
  using (is_admin());

-- ------------------------------------------------------------
-- 4. MANDATOS SEPA (domiciliación bancaria)
-- ------------------------------------------------------------
create table if not exists mandatos_sepa (
  id uuid primary key default gen_random_uuid(),
  socio_id uuid not null references socios(id) on delete cascade,
  firmado_por uuid references adultos(id),
  iban text not null,
  archivo_url text not null,
  vigente boolean not null default true,
  created_at timestamptz not null default now()
);

alter table mandatos_sepa enable row level security;

-- La familia puede CREAR un mandato (rellenar y firmar), pero no verlo
-- después: solo select para admins.
create policy "socios crean su mandato sepa" on mandatos_sepa for insert
  with check (socio_id = mi_socio_id());

create policy "admins ven todos los mandatos" on mandatos_sepa for select
  using (is_admin());

create policy "admins gestionan mandatos" on mandatos_sepa for update
  using (is_admin());

-- ------------------------------------------------------------
-- 5. EVENTOS
-- ------------------------------------------------------------
create table if not exists eventos (
  id uuid primary key default gen_random_uuid(),
  titulo text not null,
  descripcion text,
  fecha timestamptz,
  activo boolean not null default true,
  tipo_elegibilidad text not null default 'toda_familia'
    check (tipo_elegibilidad in ('toda_familia','alumnos','adultos')),
  elegibilidad_modo text check (elegibilidad_modo in ('curso','edad')),
  cursos_permitidos jsonb,
  edad_min integer,
  edad_max integer,
  aforo_total integer,
  permite_invitados boolean not null default false,
  precio_invitado numeric(8,2),
  voluntariado_habilitado boolean not null default false,
  voluntariado_excluye_asistencia boolean not null default false,
  created_by uuid references adultos(id),
  created_at timestamptz not null default now()
);

alter table eventos enable row level security;

create policy "todos ven eventos activos" on eventos for select
  using (activo = true or is_admin());

create policy "admins gestionan eventos" on eventos for all
  using (is_admin())
  with check (is_admin());

-- ------------------------------------------------------------
-- 6. ACTIVIDADES (dentro de un evento)
-- ------------------------------------------------------------
create table if not exists evento_actividades (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  nombre text not null,
  horario text,
  aforo integer,
  elegibilidad_modo text check (elegibilidad_modo in ('curso','edad')),
  cursos_permitidos jsonb,
  edad_min integer,
  edad_max integer,
  voluntariado_habilitado boolean not null default false,
  voluntariado_excluye_asistencia boolean not null default false,
  created_at timestamptz not null default now()
);

alter table evento_actividades enable row level security;

create policy "todos ven actividades de eventos visibles" on evento_actividades for select
  using (
    exists (select 1 from eventos e where e.id = evento_id and (e.activo = true or is_admin()))
  );

create policy "admins gestionan actividades" on evento_actividades for all
  using (is_admin())
  with check (is_admin());

-- ------------------------------------------------------------
-- 7. EXCLUSIONES ENTRE ACTIVIDADES (pares simétricos)
-- ------------------------------------------------------------
create table if not exists actividad_exclusiones (
  id uuid primary key default gen_random_uuid(),
  actividad_id_1 uuid not null references evento_actividades(id) on delete cascade,
  actividad_id_2 uuid not null references evento_actividades(id) on delete cascade,
  created_at timestamptz not null default now(),
  check (actividad_id_1 <> actividad_id_2)
);

alter table actividad_exclusiones enable row level security;

create policy "todos ven exclusiones" on actividad_exclusiones for select
  using (true);

create policy "admins gestionan exclusiones" on actividad_exclusiones for all
  using (is_admin())
  with check (is_admin());

-- ------------------------------------------------------------
-- 8. INSCRIPCIONES A EVENTOS/ACTIVIDADES
-- ------------------------------------------------------------
create table if not exists evento_inscripciones (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  actividad_id uuid references evento_actividades(id) on delete cascade,
  tipo_miembro text not null check (tipo_miembro in ('adulto','alumno','invitado','publico')),
  socio_id uuid references socios(id),
  adulto_id uuid references adultos(id),
  alumno_id uuid references alumnos(id),
  nombre_invitado text,
  nombre_contacto text,
  email_contacto text,
  telefono_contacto text,
  es_voluntario boolean not null default false,
  created_at timestamptz not null default now(),
  check (
    (tipo_miembro = 'adulto' and adulto_id is not null and socio_id is not null) or
    (tipo_miembro = 'alumno' and alumno_id is not null and socio_id is not null) or
    (tipo_miembro = 'invitado' and nombre_invitado is not null and socio_id is not null) or
    (tipo_miembro = 'publico' and nombre_contacto is not null and email_contacto is not null)
  )
);

alter table evento_inscripciones enable row level security;

create policy "socios gestionan inscripciones de su familia" on evento_inscripciones for all
  using (socio_id = mi_socio_id())
  with check (socio_id = mi_socio_id());

create policy "publico se inscribe sin login" on evento_inscripciones for insert
  with check (tipo_miembro = 'publico' and socio_id is null);

create policy "admins ven y gestionan todas las inscripciones" on evento_inscripciones for all
  using (is_admin());

create or replace function evento_plazas_disponibles(p_evento_id uuid)
returns integer language sql security definer set search_path = public stable as $$
  select case when e.aforo_total is null then null
    else e.aforo_total - (select count(*) from evento_inscripciones i where i.evento_id = p_evento_id)::integer
  end
  from eventos e where e.id = p_evento_id;
$$;
grant execute on function evento_plazas_disponibles(uuid) to authenticated, anon;

create or replace function actividad_plazas_disponibles(p_actividad_id uuid)
returns integer language sql security definer set search_path = public stable as $$
  select case when a.aforo is null then null
    else a.aforo - (select count(*) from evento_inscripciones i where i.actividad_id = p_actividad_id)::integer
  end
  from evento_actividades a where a.id = p_actividad_id;
$$;
grant execute on function actividad_plazas_disponibles(uuid) to authenticated, anon;

create or replace function siguiente_numero_secuencial()
returns text language sql security definer set search_path = public as $$
  select lpad((coalesce(max(numero_secuencial::int), 0) + 1)::text, 4, '0')
  from socios where numero_secuencial is not null;
$$;
grant execute on function siguiente_numero_secuencial() to authenticated;

-- ------------------------------------------------------------
-- 8b. MOCHILA JUGONA EXPLORADORA
-- ------------------------------------------------------------
create table if not exists mochila_cola (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('socio', 'no_socio')),
  socio_id uuid references socios(id) on delete cascade,
  nombre_contacto text,
  email_contacto text,
  telefono_contacto text,
  posicion integer not null,
  fecha_entrega date,
  fecha_devolucion_prevista date,
  notificado_en timestamptz,
  created_at timestamptz not null default now(),
  check (
    (tipo = 'socio' and socio_id is not null) or
    (tipo = 'no_socio' and socio_id is null and nombre_contacto is not null and email_contacto is not null)
  )
);

create unique index if not exists mochila_cola_socio_unico
  on mochila_cola (socio_id) where socio_id is not null;

create unique index if not exists mochila_cola_posicion_unica
  on mochila_cola (posicion);

alter table mochila_cola enable row level security;

create or replace function mochila_asignar_posicion()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  lock table mochila_cola in share row exclusive mode;
  new.posicion := coalesce((select max(posicion) from mochila_cola), 0) + 1;
  return new;
end;
$$;

create trigger mochila_cola_asignar_posicion
before insert on mochila_cola
for each row execute function mochila_asignar_posicion();

create policy "socios ven su propia entrada en la mochila" on mochila_cola for select
  using (socio_id = mi_socio_id());

create policy "socios se apuntan a la mochila" on mochila_cola for insert
  with check (tipo = 'socio' and socio_id = mi_socio_id());

create policy "admins gestionan toda la mochila" on mochila_cola for all
  using (is_admin())
  with check (is_admin());

create table if not exists mochila_historial (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('socio', 'no_socio')),
  socio_id uuid references socios(id) on delete set null,
  numero_socio_completo text,
  nombre_familia text not null,
  fecha_entrega date not null,
  fecha_devolucion date not null,
  created_at timestamptz not null default now()
);

alter table mochila_historial enable row level security;

create policy "admins ven y gestionan el historial de la mochila" on mochila_historial for all
  using (is_admin())
  with check (is_admin());

create table if not exists mochila_config (
  id smallint primary key default 1 check (id = 1),
  importe_deposito numeric(8,2) not null default 20,
  importe_alquiler numeric(8,2) not null default 5,
  updated_at timestamptz not null default now()
);
insert into mochila_config (id) values (1) on conflict (id) do nothing;

alter table mochila_config enable row level security;

create policy "todos ven la configuracion de la mochila" on mochila_config for select
  using (true);

create policy "admins editan la configuracion de la mochila" on mochila_config for all
  using (is_admin())
  with check (is_admin());

create or replace function mochila_cola_length()
returns integer language sql security definer set search_path = public stable as $$
  select count(*)::integer from mochila_cola;
$$;
grant execute on function mochila_cola_length() to authenticated, anon;

create or replace function mochila_posponer(p_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_entrada mochila_cola;
  v_siguiente mochila_cola;
  v_nuevo_p1 uuid;
begin
  lock table mochila_cola in share row exclusive mode;

  select * into v_entrada from mochila_cola where id = p_id;
  if not found then
    raise exception 'La entrada no existe.';
  end if;
  if not (is_admin() or v_entrada.socio_id = mi_socio_id()) then
    raise exception 'No tienes permiso sobre esta entrada.';
  end if;
  if v_entrada.posicion = 0 then
    raise exception 'No puedes posponer una mochila que ya tienes en tu poder.';
  end if;

  select * into v_siguiente from mochila_cola where posicion = v_entrada.posicion + 1;
  if not found then
    return null;
  end if;

  update mochila_cola set posicion = v_entrada.posicion where id = v_siguiente.id;
  update mochila_cola set posicion = v_siguiente.posicion where id = v_entrada.id;

  if v_entrada.posicion = 1 then
    v_nuevo_p1 := v_siguiente.id;
    update mochila_cola set notificado_en = now() where id = v_nuevo_p1;
  end if;

  return v_nuevo_p1;
end;
$$;
grant execute on function mochila_posponer(uuid) to authenticated;

create or replace function mochila_admin_pasar_semana()
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;
  select id into v_id from mochila_cola where posicion = 1;
  if v_id is null then
    raise exception 'No hay nadie en la posición 1.';
  end if;
  return mochila_posponer(v_id);
end;
$$;
grant execute on function mochila_admin_pasar_semana() to authenticated;

create or replace function mochila_salir(p_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_entrada mochila_cola;
  v_nuevo_p1 uuid;
begin
  lock table mochila_cola in share row exclusive mode;

  select * into v_entrada from mochila_cola where id = p_id;
  if not found then
    raise exception 'La entrada no existe.';
  end if;
  if not (is_admin() or v_entrada.socio_id = mi_socio_id()) then
    raise exception 'No tienes permiso sobre esta entrada.';
  end if;
  if v_entrada.posicion = 0 then
    raise exception 'Esta familia tiene la mochila actualmente; hay que marcarla como devuelta, no eliminarla.';
  end if;

  delete from mochila_cola where id = p_id;
  update mochila_cola set posicion = posicion - 1 where posicion > v_entrada.posicion;

  if v_entrada.posicion = 1 then
    select id into v_nuevo_p1 from mochila_cola where posicion = 1;
    if v_nuevo_p1 is not null then
      update mochila_cola set notificado_en = now() where id = v_nuevo_p1;
    end if;
  end if;

  return v_nuevo_p1;
end;
$$;
grant execute on function mochila_salir(uuid) to authenticated;

create or replace function mochila_admin_entregar(p_fecha date default current_date)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_actual_id uuid;
  v_entrada mochila_cola;
  v_nuevo_p1 uuid;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  lock table mochila_cola in share row exclusive mode;

  select id into v_actual_id from mochila_cola where posicion = 0;
  if v_actual_id is not null then
    raise exception 'Ya hay una familia con la mochila; márcala como devuelta antes de entregarla de nuevo.';
  end if;

  select * into v_entrada from mochila_cola where posicion = 1;
  if not found then
    raise exception 'No hay nadie en la cola.';
  end if;

  update mochila_cola
    set posicion = 0, fecha_entrega = p_fecha, fecha_devolucion_prevista = p_fecha + 7
    where id = v_entrada.id;

  update mochila_cola set posicion = posicion - 1 where posicion > 1;

  select id into v_nuevo_p1 from mochila_cola where posicion = 1;
  if v_nuevo_p1 is not null then
    update mochila_cola set notificado_en = now() where id = v_nuevo_p1;
  end if;

  return v_nuevo_p1;
end;
$$;
grant execute on function mochila_admin_entregar(date) to authenticated;

create or replace function mochila_admin_devuelto(p_fecha_devolucion date default current_date)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_entrada mochila_cola;
  v_nombre_familia text;
  v_numero_socio text;
  v_historial_id uuid;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  select * into v_entrada from mochila_cola where posicion = 0;
  if not found then
    raise exception 'Nadie tiene la mochila actualmente.';
  end if;

  if v_entrada.tipo = 'socio' then
    select s.numero_socio_completo, a.nombre || ' ' || a.apellidos
      into v_numero_socio, v_nombre_familia
      from socios s
      join adultos a on a.socio_id = s.id
      where s.id = v_entrada.socio_id
      order by a.created_at
      limit 1;
  else
    v_numero_socio := null;
    v_nombre_familia := v_entrada.nombre_contacto;
  end if;

  insert into mochila_historial (tipo, socio_id, numero_socio_completo, nombre_familia, fecha_entrega, fecha_devolucion)
  values (v_entrada.tipo, v_entrada.socio_id, v_numero_socio, coalesce(v_nombre_familia, '(sin nombre)'), v_entrada.fecha_entrega, p_fecha_devolucion)
  returning id into v_historial_id;

  delete from mochila_cola where id = v_entrada.id;

  return v_historial_id;
end;
$$;
grant execute on function mochila_admin_devuelto(date) to authenticated;

-- ------------------------------------------------------------
-- 9. COMPROBANTES DE PAGO (cuota anual, invitados y mochila)
-- ------------------------------------------------------------
create table if not exists comprobantes_pago (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('cuota_socio','invitado_evento','mochila_no_socio')),
  socio_id uuid references socios(id) on delete cascade,
  evento_inscripcion_id uuid references evento_inscripciones(id) on delete cascade,
  mochila_cola_id uuid references mochila_cola(id) on delete set null,
  archivo_url text not null,
  verificado boolean not null default false,
  reembolsado boolean not null default false,
  created_at timestamptz not null default now(),
  check (
    (tipo = 'cuota_socio' and socio_id is not null) or
    (tipo = 'invitado_evento' and evento_inscripcion_id is not null) or
    (tipo = 'mochila_no_socio' and mochila_cola_id is not null)
  )
);

alter table comprobantes_pago enable row level security;

create policy "socios suben su comprobante de cuota" on comprobantes_pago for insert
  with check (tipo = 'cuota_socio' and socio_id = mi_socio_id());

create policy "cualquiera sube comprobante de invitado" on comprobantes_pago for insert
  with check (tipo = 'invitado_evento');

create policy "admins ven y gestionan comprobantes" on comprobantes_pago for all
  using (is_admin());

-- ------------------------------------------------------------
-- 10. DOCUMENTOS DE EVENTO (plantilla a firmar, o subida libre)
-- ------------------------------------------------------------
create table if not exists documentos_evento (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  aplica_a text not null check (aplica_a in ('adulto','alumno')),
  tipo_documento text not null default 'plantilla_firma'
    check (tipo_documento in ('plantilla_firma','archivo_libre')),
  elegibilidad_modo text check (elegibilidad_modo in ('curso','edad')),
  cursos_permitidos jsonb,
  edad_min integer,
  edad_max integer,
  archivo_base_url text,
  campos jsonb,
  created_at timestamptz not null default now()
);

alter table documentos_evento enable row level security;

create policy "todos ven documentos de eventos visibles" on documentos_evento for select
  using (
    exists (select 1 from eventos e where e.id = evento_id and (e.activo = true or is_admin()))
  );

create policy "admins gestionan documentos de evento" on documentos_evento for all
  using (is_admin())
  with check (is_admin());

create table if not exists documentos_evento_respuestas (
  id uuid primary key default gen_random_uuid(),
  documento_evento_id uuid not null references documentos_evento(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  adulto_id uuid references adultos(id),
  alumno_id uuid references alumnos(id),
  archivo_final_url text not null,
  datos_finales jsonb,
  aviso_diferencias boolean not null default false,
  created_at timestamptz not null default now()
);

alter table documentos_evento_respuestas enable row level security;

create policy "socios crean y ven sus respuestas de documento" on documentos_evento_respuestas for all
  using (socio_id = mi_socio_id())
  with check (socio_id = mi_socio_id());

create policy "admins ven todas las respuestas de documento" on documentos_evento_respuestas for select
  using (is_admin());

-- ------------------------------------------------------------
-- 11. CATÁLOGO DE LIBROS Y PRÉSTAMO
-- ------------------------------------------------------------
create table if not exists libros_catalogo (
  id uuid primary key default gen_random_uuid(),
  etapa text not null check (etapa in ('Infantil','Primaria','ESO','Bachillerato')),
  curso text not null,
  titulo text not null,
  editorial text not null,
  isbn text not null,
  asignatura text not null check (asignatura in ('Lengua', 'Inglés', 'Alemán')),
  stock integer not null default 0,
  created_at timestamptz not null default now()
);

alter table libros_catalogo enable row level security;

create policy "todos ven el catalogo de libros" on libros_catalogo for select
  using (true);

create policy "admins gestionan el catalogo" on libros_catalogo for all
  using (is_admin())
  with check (is_admin());

-- Ejemplares físicos individuales. El código es el número impreso en el
-- libro (p.ej. "0001"), lo asigna el admin a mano al dar de alta cada
-- copia física. Único en todo el catálogo, no solo dentro de un título.
create table if not exists libros_ejemplares (
  id uuid primary key default gen_random_uuid(),
  libro_id uuid not null references libros_catalogo(id) on delete cascade,
  codigo text not null,
  estado text not null default 'disponible' check (estado in ('disponible', 'prestado', 'perdido', 'baja')),
  created_at timestamptz not null default now()
);
create unique index if not exists libros_ejemplares_codigo_unico on libros_ejemplares (codigo);

alter table libros_ejemplares enable row level security;
create policy "todos ven los ejemplares" on libros_ejemplares for select using (true);
create policy "admins gestionan los ejemplares" on libros_ejemplares for all
  using (is_admin()) with check (is_admin());

-- libros_catalogo.stock ya no se edita a mano: es el total de ejemplares
-- de ese título que no estén de baja, recalculado automáticamente.
create or replace function recalcular_stock_libro()
returns trigger language plpgsql security definer as $$
declare
  v_libro_id uuid;
begin
  v_libro_id := coalesce(new.libro_id, old.libro_id);
  update libros_catalogo
    set stock = (select count(*) from libros_ejemplares where libro_id = v_libro_id and estado <> 'baja')
    where id = v_libro_id;
  return null;
end;
$$;

create trigger trg_recalcular_stock_libro
after insert or update or delete on libros_ejemplares
for each row execute function recalcular_stock_libro();

-- Convocatorias de préstamo (la ventana de tiempo para pedir). El cierre
-- de peticiones es automático por fecha; el reparto lo dispara el admin
-- con un botón.
create table if not exists prestamo_convocatorias (
  id uuid primary key default gen_random_uuid(),
  fecha_cierre timestamptz not null,
  estado text not null default 'abierta' check (estado in ('abierta', 'repartida')),
  created_at timestamptz not null default now()
);
create unique index if not exists prestamo_convocatorias_una_abierta
  on prestamo_convocatorias ((estado = 'abierta')) where estado = 'abierta';

alter table prestamo_convocatorias enable row level security;
create policy "todos ven las convocatorias de prestamo" on prestamo_convocatorias for select
  using (true);
create policy "admins gestionan las convocatorias de prestamo" on prestamo_convocatorias for all
  using (is_admin())
  with check (is_admin());

create table if not exists prestamo_items (
  id uuid primary key default gen_random_uuid(),
  alumno_id uuid references alumnos(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  libro_id uuid not null references libros_catalogo(id),
  tipo text not null default 'solicitud' check (tipo in ('solicitud','donacion')),
  convocatoria_id uuid references prestamo_convocatorias(id) on delete cascade,
  ejemplar_id uuid references libros_ejemplares(id) on delete set null,
  estado text not null default 'pendiente' check (estado in ('pendiente', 'asignado', 'no_asignado')),
  fecha_asignacion date,
  fecha_devolucion date,
  created_at timestamptz not null default now(),
  check (tipo = 'donacion' or alumno_id is not null),
  check (tipo = 'donacion' or convocatoria_id is not null)
);

alter table prestamo_items enable row level security;

create policy "socios ven sus propias solicitudes" on prestamo_items for select
  using (socio_id = mi_socio_id());

create policy "socios piden libros durante la convocatoria abierta" on prestamo_items for insert
  with check (
    socio_id = mi_socio_id()
    and (
      tipo = 'donacion'
      or exists (
        select 1 from prestamo_convocatorias c
        where c.id = convocatoria_id and c.estado = 'abierta' and now() < c.fecha_cierre
      )
    )
  );

create policy "socios borran sus solicitudes pendientes" on prestamo_items for delete
  using (
    socio_id = mi_socio_id()
    and estado = 'pendiente'
    and exists (
      select 1 from prestamo_convocatorias c
      where c.id = convocatoria_id and c.estado = 'abierta' and now() < c.fecha_cierre
    )
  );

create policy "admins ven y gestionan todas las solicitudes" on prestamo_items for all
  using (is_admin());

create or replace function prestamo_admin_asignar(p_item_id uuid, p_ejemplar_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_item prestamo_items;
  v_ejemplar libros_ejemplares;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  select * into v_item from prestamo_items where id = p_item_id;
  if not found then
    raise exception 'La solicitud no existe.';
  end if;

  select * into v_ejemplar from libros_ejemplares where id = p_ejemplar_id;
  if not found then
    raise exception 'El ejemplar no existe.';
  end if;
  if v_ejemplar.libro_id <> v_item.libro_id then
    raise exception 'Ese ejemplar no es del mismo título que la solicitud.';
  end if;
  if v_ejemplar.estado <> 'disponible' and v_item.ejemplar_id <> p_ejemplar_id then
    raise exception 'Ese ejemplar no está disponible.';
  end if;

  if v_item.ejemplar_id is not null and v_item.ejemplar_id <> p_ejemplar_id then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;

  update libros_ejemplares set estado = 'prestado' where id = p_ejemplar_id;
  update prestamo_items
    set ejemplar_id = p_ejemplar_id, estado = 'asignado', fecha_asignacion = coalesce(fecha_asignacion, current_date)
    where id = p_item_id;
end;
$$;
grant execute on function prestamo_admin_asignar(uuid, uuid) to authenticated;

create or replace function prestamo_admin_quitar(p_item_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_item prestamo_items;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  select * into v_item from prestamo_items where id = p_item_id;
  if not found then
    raise exception 'La solicitud no existe.';
  end if;

  if v_item.ejemplar_id is not null then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;

  update prestamo_items
    set ejemplar_id = null, estado = 'no_asignado', fecha_asignacion = null
    where id = p_item_id;
end;
$$;
grant execute on function prestamo_admin_quitar(uuid) to authenticated;

create or replace function prestamo_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  update libros_ejemplares
    set estado = 'disponible'
    where id in (
      select ejemplar_id from prestamo_items
      where convocatoria_id = p_convocatoria_id and ejemplar_id is not null
    );

  update prestamo_items
    set ejemplar_id = null, estado = 'pendiente', fecha_asignacion = null
    where convocatoria_id = p_convocatoria_id and tipo = 'solicitud';

  update prestamo_convocatorias set estado = 'abierta' where id = p_convocatoria_id;
end;
$$;
grant execute on function prestamo_admin_resetear_reparto(uuid) to authenticated;

-- ------------------------------------------------------------
-- 12. DOCUMENTOS / NEWSLETTERS (sin cambios respecto a v1)
-- ------------------------------------------------------------
create table if not exists documentos (
  id uuid primary key default gen_random_uuid(),
  titulo text not null,
  categoria text not null default 'documento' check (categoria in ('newsletter','documento')),
  url text not null,
  fecha date,
  activo boolean not null default true,
  created_by uuid references adultos(id),
  created_at timestamptz not null default now()
);

alter table documentos enable row level security;

create policy "todos ven documentos activos" on documentos for select
  using (activo = true or is_admin());

create policy "admins gestionan documentos" on documentos for all
  using (is_admin())
  with check (is_admin());

-- ------------------------------------------------------------
-- 13. FOTOS DE CARRUSEL (portada si evento_id es null, o de un evento)
-- ------------------------------------------------------------
create table if not exists fotos_carrusel (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid references eventos(id) on delete cascade,
  url text not null,
  orden integer not null default 0,
  created_at timestamptz not null default now()
);

alter table fotos_carrusel enable row level security;

create policy "todos ven fotos de carrusel" on fotos_carrusel for select
  using (
    evento_id is null
    or exists (select 1 from eventos e where e.id = evento_id and (e.activo = true or is_admin()))
  );

create policy "admins gestionan fotos de carrusel" on fotos_carrusel for all
  using (is_admin())
  with check (is_admin());

insert into storage.buckets (id, name, public) values ('carrusel', 'carrusel', true) on conflict (id) do nothing;

create policy "lectura publica bucket carrusel" on storage.objects for select
  using (bucket_id = 'carrusel');
create policy "admins suben bucket carrusel" on storage.objects for insert
  with check (bucket_id = 'carrusel' and is_admin());
create policy "admins borran bucket carrusel" on storage.objects for delete
  using (bucket_id = 'carrusel' and is_admin());

-- ------------------------------------------------------------
-- BUCKETS DE ALMACENAMIENTO
-- ------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('documentos', 'documentos', true) on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('comprobantes', 'comprobantes', false) on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('mandatos-sepa', 'mandatos-sepa', false) on conflict (id) do nothing;
insert into storage.buckets (id, name, public) values ('documentos-evento', 'documentos-evento', false) on conflict (id) do nothing;

create policy "lectura publica bucket documentos" on storage.objects for select
  using (bucket_id = 'documentos');
create policy "admins suben bucket documentos" on storage.objects for insert
  with check (bucket_id = 'documentos' and is_admin());
create policy "admins borran bucket documentos" on storage.objects for delete
  using (bucket_id = 'documentos' and is_admin());

create policy "usuarios suben comprobantes" on storage.objects for insert
  with check (bucket_id = 'comprobantes');
create policy "admins leen comprobantes" on storage.objects for select
  using (bucket_id = 'comprobantes' and is_admin());

create policy "usuarios suben mandatos sepa" on storage.objects for insert
  with check (bucket_id = 'mandatos-sepa');
create policy "admins leen mandatos sepa" on storage.objects for select
  using (bucket_id = 'mandatos-sepa' and is_admin());

create policy "usuarios suben documentos de evento" on storage.objects for insert
  with check (bucket_id = 'documentos-evento');
create policy "todos leen documentos de evento visibles" on storage.objects for select
  using (bucket_id = 'documentos-evento');
create policy "admins suben plantillas de documentos de evento" on storage.objects for update
  using (bucket_id = 'documentos-evento' and is_admin());

-- ============================================================
-- FIN DEL ESQUEMA V2
-- Siguiente paso: crear el primer admin a mano (socio + adulto con
-- role='admin'), ver README.
-- ============================================================

-- ------------------------------------------------------------
-- 13. ENTREGA DE UNIFORMES
-- ------------------------------------------------------------
-- ==================================================================
-- ENTREGA DE UNIFORMES — catálogo, convocatorias y pedidos priorizados.
-- El reparto en sí (algoritmo) va en la función de Netlify
-- uniformes-repartir.js; aquí solo van las tablas, RLS y las acciones
-- de admin para editar a mano después del reparto.
-- ==================================================================

-- 1. Catálogo de prendas ---------------------------------------------------
create table if not exists prendas_catalogo (
  id uuid primary key default gen_random_uuid(),
  tipo text not null check (tipo in ('Sudadera', 'Pantalón Largo', 'Pantalón Corto', 'Camiseta', 'Baby')),
  talla text not null check (talla in ('1','2','3','4','6','8','10','12','14','16','18','20')),
  stock integer not null default 0,
  created_at timestamptz not null default now(),
  check (tipo <> 'Baby' or talla in ('1','2','3','4','6'))
);
create unique index if not exists prendas_catalogo_tipo_talla_unico on prendas_catalogo (tipo, talla);

alter table prendas_catalogo enable row level security;
create policy "todos ven el catalogo de prendas" on prendas_catalogo for select using (true);
create policy "admins gestionan el catalogo de prendas" on prendas_catalogo for all
  using (is_admin()) with check (is_admin());

-- 2. Convocatorias de uniformes ---------------------------------------------
create table if not exists uniformes_convocatorias (
  id uuid primary key default gen_random_uuid(),
  fecha_cierre timestamptz not null,
  estado text not null default 'abierta' check (estado in ('abierta', 'repartida')),
  created_at timestamptz not null default now()
);
create unique index if not exists uniformes_convocatorias_una_abierta
  on uniformes_convocatorias ((estado = 'abierta')) where estado = 'abierta';

alter table uniformes_convocatorias enable row level security;
create policy "todos ven las convocatorias de uniformes" on uniformes_convocatorias for select
  using (true);
create policy "admins gestionan las convocatorias de uniformes" on uniformes_convocatorias for all
  using (is_admin())
  with check (is_admin());

-- 3. Pedidos (3 prioridades por alumno) --------------------------------------
-- prioridad 0 = asignación manual del admin (no es una de las 3 opciones
-- reales de la familia, sino un ajuste posterior al reparto).
create table if not exists uniformes_pedidos (
  id uuid primary key default gen_random_uuid(),
  convocatoria_id uuid not null references uniformes_convocatorias(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  alumno_id uuid not null references alumnos(id) on delete cascade,
  prioridad integer not null check (prioridad in (0, 1, 2, 3)),
  prenda_id uuid not null references prendas_catalogo(id),
  estado text not null default 'pendiente' check (estado in ('pendiente', 'asignado', 'no_asignado')),
  created_at timestamptz not null default now()
);
create unique index if not exists uniformes_pedidos_unico on uniformes_pedidos (alumno_id, convocatoria_id, prioridad);

alter table uniformes_pedidos enable row level security;

create policy "socios ven sus propios pedidos de uniformes" on uniformes_pedidos for select
  using (socio_id = mi_socio_id());

create policy "socios piden uniformes durante la convocatoria abierta" on uniformes_pedidos for insert
  with check (
    socio_id = mi_socio_id()
    and prioridad in (1, 2, 3)
    and exists (
      select 1 from uniformes_convocatorias c
      where c.id = convocatoria_id and c.estado = 'abierta' and now() < c.fecha_cierre
    )
  );

create policy "socios borran sus pedidos pendientes" on uniformes_pedidos for delete
  using (
    socio_id = mi_socio_id()
    and estado = 'pendiente'
    and exists (
      select 1 from uniformes_convocatorias c
      where c.id = convocatoria_id and c.estado = 'abierta' and now() < c.fecha_cierre
    )
  );

create policy "admins ven y gestionan todos los pedidos de uniformes" on uniformes_pedidos for all
  using (is_admin());

-- 4. Acciones de admin tras el reparto ---------------------------------------

-- Asigna (o reasigna) una prenda concreta a un alumno. Si el alumno ya
-- tenía otra prenda asignada en esta convocatoria, la devuelve al stock.
-- Si la prenda no era una de sus 3 opciones originales, crea una fila
-- nueva con prioridad = 0 para dejar constancia de que fue un ajuste manual.
create or replace function uniformes_admin_asignar(p_alumno_id uuid, p_convocatoria_id uuid, p_prenda_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid;
  v_actual uniformes_pedidos;
  v_stock integer;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  select socio_id into v_socio_id from alumnos where id = p_alumno_id;
  if v_socio_id is null then
    raise exception 'El alumno no existe.';
  end if;

  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';

  if found and v_actual.prenda_id = p_prenda_id then
    return; -- ya estaba asignada esta misma prenda, nada que hacer
  end if;

  if found then
    update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;
    if v_actual.prioridad = 0 then
      delete from uniformes_pedidos where id = v_actual.id;
    else
      update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
    end if;
  end if;

  select stock into v_stock from prendas_catalogo where id = p_prenda_id;
  if v_stock is null or v_stock < 1 then
    raise exception 'Esa prenda no tiene stock disponible.';
  end if;

  update prendas_catalogo set stock = stock - 1 where id = p_prenda_id;

  insert into uniformes_pedidos (convocatoria_id, socio_id, alumno_id, prioridad, prenda_id, estado)
  values (p_convocatoria_id, v_socio_id, p_alumno_id, 0, p_prenda_id, 'asignado')
  on conflict (alumno_id, convocatoria_id, prioridad)
  do update set prenda_id = excluded.prenda_id, estado = 'asignado';
end;
$$;
grant execute on function uniformes_admin_asignar(uuid, uuid, uuid) to authenticated;

-- Quita la prenda asignada a un alumno; la devuelve al stock.
create or replace function uniformes_admin_quitar(p_alumno_id uuid, p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_actual uniformes_pedidos;
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';
  if not found then
    raise exception 'Este alumno no tiene ninguna prenda asignada.';
  end if;

  update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;

  if v_actual.prioridad = 0 then
    delete from uniformes_pedidos where id = v_actual.id;
  else
    update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
  end if;
end;
$$;
grant execute on function uniformes_admin_quitar(uuid, uuid) to authenticated;

-- Deshace TODO el reparto de una convocatoria: devuelve todo el stock
-- asignado, borra los ajustes manuales, vuelve los pedidos originales a
-- "pendiente" y reabre la convocatoria.
create or replace function uniformes_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then
    raise exception 'Solo un admin puede hacer esto.';
  end if;

  update prendas_catalogo set stock = stock + 1
    where id in (
      select prenda_id from uniformes_pedidos
      where convocatoria_id = p_convocatoria_id and estado = 'asignado'
    );

  delete from uniformes_pedidos where convocatoria_id = p_convocatoria_id and prioridad = 0;

  update uniformes_pedidos
    set estado = 'pendiente'
    where convocatoria_id = p_convocatoria_id and prioridad in (1, 2, 3);

  update uniformes_convocatorias set estado = 'abierta' where id = p_convocatoria_id;
end;
$$;
grant execute on function uniformes_admin_resetear_reparto(uuid) to authenticated;

-- ------------------------------------------------------------
-- 14. ENCUESTAS
-- ------------------------------------------------------------
-- ==================================================================
-- ENCUESTAS — opción única, opción múltiple y texto libre, con
-- anonimato opcional por encuesta. Todas las escrituras del socio pasan
-- por la función encuesta_responder(), que hace las comprobaciones y
-- las inserciones en una sola transacción atómica.
-- ==================================================================

-- 1. La encuesta en sí -----------------------------------------------------
create table if not exists encuestas (
  id uuid primary key default gen_random_uuid(),
  titulo text not null,
  descripcion text,
  anonima boolean not null default false,
  fecha_cierre timestamptz, -- null = sin fecha, se cierra a mano
  estado text not null default 'abierta' check (estado in ('abierta', 'cerrada')),
  created_at timestamptz not null default now()
);

alter table encuestas enable row level security;
create policy "todos ven las encuestas" on encuestas for select using (true);
create policy "admins gestionan las encuestas" on encuestas for all
  using (is_admin()) with check (is_admin());

-- 2. Preguntas ---------------------------------------------------------------
create table if not exists encuesta_preguntas (
  id uuid primary key default gen_random_uuid(),
  encuesta_id uuid not null references encuestas(id) on delete cascade,
  texto text not null,
  tipo text not null check (tipo in ('opcion_unica', 'opcion_multiple', 'texto_libre')),
  orden integer not null default 0
);

alter table encuesta_preguntas enable row level security;
create policy "todos ven las preguntas" on encuesta_preguntas for select using (true);
create policy "admins gestionan las preguntas" on encuesta_preguntas for all
  using (is_admin()) with check (is_admin());

-- 3. Opciones (solo para opcion_unica / opcion_multiple) ----------------------
create table if not exists encuesta_opciones (
  id uuid primary key default gen_random_uuid(),
  pregunta_id uuid not null references encuesta_preguntas(id) on delete cascade,
  texto text not null,
  orden integer not null default 0
);

alter table encuesta_opciones enable row level security;
create policy "todos ven las opciones" on encuesta_opciones for select using (true);
create policy "admins gestionan las opciones" on encuesta_opciones for all
  using (is_admin()) with check (is_admin());

-- 4. Control de quién ha respondido (separado de las respuestas en sí,
--    para que una encuesta anónima pueda impedir el doble envío sin que
--    eso permita rastrear qué contestó cada persona) ------------------------
create table if not exists encuesta_control_respondidos (
  encuesta_id uuid not null references encuestas(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (encuesta_id, socio_id)
);

alter table encuesta_control_respondidos enable row level security;
create policy "socios ven si ya respondieron" on encuesta_control_respondidos for select
  using (socio_id = mi_socio_id());
create policy "admins ven quien ha respondido" on encuesta_control_respondidos for select
  using (is_admin());

-- 5. Envíos (un envío = una persona completando la encuesta una vez) ---------
-- socio_id queda NULL cuando la encuesta es anónima: es la única
-- garantía real de anonimato, así que ninguna función debe rellenarlo
-- en ese caso.
create table if not exists encuesta_envios (
  id uuid primary key default gen_random_uuid(),
  encuesta_id uuid not null references encuestas(id) on delete cascade,
  socio_id uuid references socios(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table encuesta_envios enable row level security;
create policy "socios ven sus propios envios" on encuesta_envios for select
  using (socio_id = mi_socio_id());
create policy "admins ven todos los envios" on encuesta_envios for select
  using (is_admin());

-- 6. Respuestas individuales ---------------------------------------------------
-- Para opcion_multiple se inserta una fila por cada opción marcada
-- (mismo envio_id, mismo pregunta_id, distinto opcion_id).
create table if not exists encuesta_respuestas (
  id uuid primary key default gen_random_uuid(),
  envio_id uuid not null references encuesta_envios(id) on delete cascade,
  pregunta_id uuid not null references encuesta_preguntas(id) on delete cascade,
  opcion_id uuid references encuesta_opciones(id) on delete cascade,
  texto_libre text,
  check (opcion_id is not null or texto_libre is not null)
);

alter table encuesta_respuestas enable row level security;
create policy "socios ven sus propias respuestas" on encuesta_respuestas for select
  using (exists (select 1 from encuesta_envios ev where ev.id = envio_id and ev.socio_id = mi_socio_id()));
create policy "admins ven todas las respuestas" on encuesta_respuestas for select
  using (is_admin());

-- 7. Responder una encuesta (única vía de escritura para un socio) -----------
-- p_respuestas es un array JSON como:
--   [{"pregunta_id": "...", "opcion_ids": ["...", "..."]},
--    {"pregunta_id": "...", "texto_libre": "..."}]
create or replace function encuesta_responder(p_encuesta_id uuid, p_respuestas jsonb)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_encuesta encuestas;
  v_socio_id uuid := mi_socio_id();
  v_envio_id uuid;
  v_item jsonb;
  v_opcion_id text;
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;

  select * into v_encuesta from encuestas where id = p_encuesta_id;
  if not found then
    raise exception 'La encuesta no existe.';
  end if;
  if v_encuesta.estado <> 'abierta' or (v_encuesta.fecha_cierre is not null and now() >= v_encuesta.fecha_cierre) then
    raise exception 'Esta encuesta ya está cerrada.';
  end if;

  if exists (select 1 from encuesta_control_respondidos where encuesta_id = p_encuesta_id and socio_id = v_socio_id) then
    raise exception 'Ya has respondido esta encuesta.';
  end if;

  insert into encuesta_control_respondidos (encuesta_id, socio_id) values (p_encuesta_id, v_socio_id);

  insert into encuesta_envios (encuesta_id, socio_id)
  values (p_encuesta_id, case when v_encuesta.anonima then null else v_socio_id end)
  returning id into v_envio_id;

  for v_item in select * from jsonb_array_elements(p_respuestas)
  loop
    if v_item ? 'opcion_ids' then
      for v_opcion_id in select jsonb_array_elements_text(v_item -> 'opcion_ids')
      loop
        insert into encuesta_respuestas (envio_id, pregunta_id, opcion_id)
        values (v_envio_id, (v_item ->> 'pregunta_id')::uuid, v_opcion_id::uuid);
      end loop;
    else
      insert into encuesta_respuestas (envio_id, pregunta_id, texto_libre)
      values (v_envio_id, (v_item ->> 'pregunta_id')::uuid, v_item ->> 'texto_libre');
    end if;
  end loop;

  return v_envio_id;
end;
$$;
grant execute on function encuesta_responder(uuid, jsonb) to authenticated;

-- ------------------------------------------------------------
-- 15. COMENTARIO DIRECTO POR EMAIL
-- ------------------------------------------------------------
-- ==================================================================
-- COMENTARIO DIRECTO POR EMAIL — guarda copia en la base de datos
-- además de enviar el email al AMPA. Las inserciones las hacen las
-- funciones de Netlify con la Service Role (no hay política de insert
-- para usuarios normales: todo pasa por ahí).
-- ==================================================================

create table if not exists comentarios (
  id uuid primary key default gen_random_uuid(),
  origen text not null check (origen in ('publico', 'socio')),
  socio_id uuid references socios(id) on delete set null,
  nombre_contacto text,
  email_contacto text,
  mensaje text not null,
  created_at timestamptz not null default now(),
  check (origen = 'socio' or email_contacto is not null)
);

alter table comentarios enable row level security;
create policy "admins ven los comentarios" on comentarios for select
  using (is_admin());

-- ------------------------------------------------------------
-- 16. EVENTOS AVANZADO (sorteo, pareja, prioridad, concurso anonimo)
-- ------------------------------------------------------------
-- ==================================================================
-- EVENTOS — ampliación con: sorteo (simple, por pareja, o con
-- prioridad histórica), apertura diferenciada socios/no socios,
-- precio por rol, voluntariado de alumnos acompañados, concurso
-- literario anónimo hasta el fallo, y evento sin inscripción.
-- ==================================================================

-- 0. Arreglo: a documentos_evento le faltaban columnas que el frontend
--    ya usa (titulo, pagina_rellenable) — la migración que debía
--    añadirlas nunca llegó a aplicarse.
alter table documentos_evento add column if not exists titulo text not null default 'Documento';
alter table documentos_evento add column if not exists pagina_rellenable integer not null default 1;
alter table documentos_evento alter column titulo drop default;
alter table documentos_evento alter column pagina_rellenable drop default;

-- 1. Nuevas columnas en eventos ---------------------------------------------
alter table eventos add column if not exists abierto_no_socios boolean not null default false;
alter table eventos add column if not exists fecha_apertura_socios timestamptz;
alter table eventos add column if not exists fecha_apertura_no_socios timestamptz;
alter table eventos add column if not exists fecha_cierre_inscripcion timestamptz;
alter table eventos add column if not exists metodo_asignacion text not null default 'aforo'
  check (metodo_asignacion in ('aforo', 'sorteo'));
alter table eventos add column if not exists requiere_pareja_adulto_alumno boolean not null default false;
alter table eventos add column if not exists usa_prioridad_historial boolean not null default false;
alter table eventos add column if not exists sorteo_realizado boolean not null default false;
alter table eventos add column if not exists sin_inscripcion boolean not null default false;
alter table eventos add column if not exists precio_adulto numeric(8,2);
alter table eventos add column if not exists precio_alumno numeric(8,2);

-- 2. Prioridad histórica del Comedor (per-adulto, no por socio, porque
--    quien visita es una persona concreta, no toda la familia) -------------
alter table adultos add column if not exists ya_visito_comedor boolean not null default false;

-- 3. Estado de la inscripción (para eventos con sorteo) y agrupación de
--    parejas adulto+alumno (Cabalgata) ---------------------------------------
alter table evento_inscripciones add column if not exists estado text not null default 'pendiente'
  check (estado in ('pendiente', 'ganador', 'no_ganador'));
alter table evento_inscripciones add column if not exists grupo_id uuid;

-- 4. Un alumno solo puede apuntarse como voluntario si ya hay un adulto
--    de su misma familia apuntado como voluntario en el mismo evento -------
create or replace function verificar_alumno_voluntario_acompanado()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.tipo_miembro = 'alumno' and new.es_voluntario = true then
    if not exists (
      select 1 from evento_inscripciones
      where evento_id = new.evento_id and socio_id = new.socio_id
        and tipo_miembro = 'adulto' and es_voluntario = true
    ) then
      raise exception 'Un alumno solo puede apuntarse como voluntario si un adulto de la familia también lo hace en este evento.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_verificar_alumno_voluntario on evento_inscripciones;
create trigger trg_verificar_alumno_voluntario
before insert on evento_inscripciones
for each row execute function verificar_alumno_voluntario_acompanado();

-- 5. Concurso literario: envío anónimo hasta que se decide el ganador -------
create table if not exists concurso_envios (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  texto text not null,
  es_ganador boolean not null default false,
  created_at timestamptz not null default now()
);

alter table concurso_envios enable row level security;
-- El admin ve el TEXTO de todos los envíos (para poder juzgarlos), pero
-- nunca a través de esta tabla sabrá quién lo escribió.
create policy "admins ven los textos de los envios" on concurso_envios for select
  using (is_admin());
create policy "admins marcan ganadores" on concurso_envios for update
  using (is_admin()) with check (is_admin());

-- La identidad solo es visible para el admin cuando ese envío concreto
-- ya está marcado como ganador. Los envíos que no ganan permanecen
-- anónimos para siempre, incluso para el admin.
create table if not exists concurso_identidades (
  envio_id uuid primary key references concurso_envios(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  alumno_id uuid references alumnos(id) on delete set null,
  created_at timestamptz not null default now()
);

alter table concurso_identidades enable row level security;
create policy "admins ven identidad solo de envios ganadores" on concurso_identidades for select
  using (
    is_admin() and exists (select 1 from concurso_envios ce where ce.id = envio_id and ce.es_ganador = true)
  );
create policy "socios ven su propio envio" on concurso_identidades for select
  using (socio_id = mi_socio_id());

-- Única vía de envío: guarda texto e identidad de forma atómica, con la
-- identidad protegida por la política de arriba desde el primer momento.
-- El concurso literario admite un envío POR ALUMNO, no uno por familia.
-- p_alumno_id pasa a ser obligatorio, se valida que pertenezca a la
-- familia del que llama, y se bloquea un segundo envío del mismo alumno
-- para el mismo evento.
create or replace function concurso_enviar_texto(p_evento_id uuid, p_texto text, p_alumno_id uuid)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid := mi_socio_id();
  v_envio_id uuid;
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;
  if p_alumno_id is null then
    raise exception 'Tienes que indicar a nombre de qué alumno/a envías el texto.';
  end if;
  if not exists (select 1 from alumnos where id = p_alumno_id and socio_id = v_socio_id) then
    raise exception 'Ese alumno/a no pertenece a tu familia.';
  end if;
  if p_texto is null or length(trim(p_texto)) = 0 then
    raise exception 'El texto no puede estar vacío.';
  end if;
  if exists (
    select 1 from concurso_identidades ci
    join concurso_envios ce on ce.id = ci.envio_id
    where ce.evento_id = p_evento_id and ci.alumno_id = p_alumno_id
  ) then
    raise exception 'Este alumno/a ya ha enviado un texto para este concurso.';
  end if;

  insert into concurso_envios (evento_id, texto) values (p_evento_id, p_texto)
  returning id into v_envio_id;

  insert into concurso_identidades (envio_id, socio_id, alumno_id)
  values (v_envio_id, v_socio_id, p_alumno_id);

  return v_envio_id;
end;
$$;
grant execute on function concurso_enviar_texto(uuid, text, uuid) to authenticated;

-- ------------------------------------------------------------
-- 17. EVENTOS: flag de concurso literario
-- ------------------------------------------------------------
alter table eventos add column if not exists usa_concurso_texto boolean not null default false;

-- ------------------------------------------------------------
-- 18. DOMICILIACION BANCARIA (mandato SEPA)
-- ------------------------------------------------------------
-- ==================================================================
-- DOMICILIACIÓN BANCARIA (mandato SEPA) — una sola plantilla global
-- gestionada por el admin (reutiliza el editor de documentoRellenable.js
-- ya construido para documentos de evento). El socio la rellena y
-- firma desde "Mis datos"; al confirmar, se activa la domiciliación al
-- instante (sin revisión de admin) y puede volver a firmar más tarde
-- para cambiar de cuenta, lo que sustituye el mandato anterior.
-- ==================================================================

-- 1. Configuración global (una sola fila) ------------------------------------
create table if not exists mandato_sepa_config (
  id smallint primary key default 1 check (id = 1),
  archivo_base_url text,
  pagina_rellenable integer not null default 1,
  campos jsonb not null default '[]'::jsonb,
  identificador_acreedor text,
  nombre_acreedor text,
  direccion_acreedor text,
  cp_acreedor text,
  pais_acreedor text default 'España',
  updated_at timestamptz not null default now()
);
insert into mandato_sepa_config (id) values (1) on conflict (id) do nothing;

alter table mandato_sepa_config enable row level security;
create policy "todos ven la config del mandato sepa" on mandato_sepa_config for select
  using (true);
create policy "admins editan la config del mandato sepa" on mandato_sepa_config for all
  using (is_admin()) with check (is_admin());

-- 2. Mandatos firmados (historial completo, uno vigente por socio) ------------
create table if not exists mandatos_sepa (
  id uuid primary key default gen_random_uuid(),
  socio_id uuid not null references socios(id) on delete cascade,
  adulto_id uuid not null references adultos(id) on delete cascade,
  iban text not null,
  archivo_final_url text not null,
  datos_finales jsonb,
  aviso_diferencias boolean not null default false,
  vigente boolean not null default true,
  created_at timestamptz not null default now()
);

alter table mandatos_sepa enable row level security;
create policy "socios ven sus propios mandatos" on mandatos_sepa for select
  using (socio_id = mi_socio_id());
create policy "admins ven y gestionan todos los mandatos" on mandatos_sepa for all
  using (is_admin());

-- 3. Firmar un mandato: guarda el mandato, retira el anterior como no
--    vigente, y activa la domiciliación al instante en socios. -------------
create or replace function mandato_sepa_firmar(
  p_iban text, p_archivo_url text, p_datos_finales jsonb, p_aviso_diferencias boolean
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid := mi_socio_id();
  v_id uuid;
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;
  if p_iban is null or length(trim(p_iban)) = 0 then
    raise exception 'Falta el IBAN.';
  end if;

  update mandatos_sepa set vigente = false where socio_id = v_socio_id and vigente = true;

  insert into mandatos_sepa (socio_id, adulto_id, iban, archivo_final_url, datos_finales, aviso_diferencias, vigente)
  values (v_socio_id, auth.uid(), p_iban, p_archivo_url, p_datos_finales, p_aviso_diferencias, true)
  returning id into v_id;

  update socios set forma_pago = 'Domiciliación Bancaria', iban = p_iban where id = v_socio_id;

  return v_id;
end;
$$;
grant execute on function mandato_sepa_firmar(text, text, jsonb, boolean) to authenticated;

-- 4. Storage privado para los mandatos firmados (contienen IBAN, no son
--    públicos como el carrusel) --------------------------------------------
insert into storage.buckets (id, name, public) values ('mandatos-sepa', 'mandatos-sepa', false)
  on conflict (id) do nothing;

create policy "socios suben su mandato firmado" on storage.objects for insert
  with check (bucket_id = 'mandatos-sepa');
create policy "socios ven su propio mandato en storage" on storage.objects for select
  using (bucket_id = 'mandatos-sepa' and (storage.foldername(name))[1] = mi_socio_id()::text);
create policy "admins ven todos los mandatos en storage" on storage.objects for select
  using (bucket_id = 'mandatos-sepa' and is_admin());

-- También para la plantilla BASE (el PDF que sube el admin una vez).
insert into storage.buckets (id, name, public) values ('mandato-sepa-plantilla', 'mandato-sepa-plantilla', true)
  on conflict (id) do nothing;
create policy "lectura publica plantilla mandato sepa" on storage.objects for select
  using (bucket_id = 'mandato-sepa-plantilla');
create policy "admins suben plantilla mandato sepa" on storage.objects for insert
  with check (bucket_id = 'mandato-sepa-plantilla' and is_admin());


-- ============================================================
-- (Añadido) Contenido de migracion-gestion-cuentas.sql
-- ============================================================
-- ============================================================
-- MIGRACIÓN: gestión de cuentas por el admin, reactivación,
-- recuperación de contraseña controlada y cierres de seguridad.
-- Se puede ejecutar más de una vez sin romper nada.
-- No borra datos, salvo las "solicitudes vacías" del punto 7.
-- ============================================================

-- 1. Socios: motivo de rechazo y marca de "ha pedido reactivar"
alter table socios add column if not exists motivo_rechazo text;
alter table socios add column if not exists reactivacion_solicitada_en timestamptz;

-- 2. Alumnos: el curso deja de ser obligatorio (el admin puede dar de
--    alta un alumno solo con nombre, apellidos y etapa)
alter table alumnos alter column curso drop not null;

-- 3. Registro de peticiones de "recuperar contraseña" (para limitar a
--    una petición cada 15 minutos por email). Solo lo usa el servidor
--    con la Service Role Key: RLS activado y sin políticas = nadie más
--    puede leerlo ni escribirlo.
create table if not exists recuperaciones_password (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  created_at timestamptz not null default now()
);
create index if not exists recuperaciones_password_email_idx on recuperaciones_password (lower(email), created_at desc);
alter table recuperaciones_password enable row level security;

-- 4. Poder quitar un adulto o un alumno aunque tenga inscripciones o
--    documentos: las referencias pasan a borrarse en cascada (o a null
--    cuando solo indican "quién lo creó").
create or replace function _rehacer_fk(p_tabla text, p_columna text, p_ref text, p_accion text)
returns void language plpgsql as $$
declare v_nombre text;
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = p_tabla and column_name = p_columna) then
    return;
  end if;
  for v_nombre in
    select c.conname from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any (c.conkey)
    where c.contype = 'f' and c.conrelid = ('public.' || p_tabla)::regclass and a.attname = p_columna
  loop
    execute format('alter table %I drop constraint %I', p_tabla, v_nombre);
  end loop;
  execute format('alter table %I add constraint %I foreign key (%I) references %I(id) on delete %s',
                 p_tabla, p_tabla || '_' || p_columna || '_fkey', p_columna, p_ref, p_accion);
end;
$$;

select _rehacer_fk('evento_inscripciones', 'adulto_id', 'adultos', 'cascade');
select _rehacer_fk('evento_inscripciones', 'alumno_id', 'alumnos', 'cascade');
select _rehacer_fk('documentos_evento_respuestas', 'adulto_id', 'adultos', 'cascade');
select _rehacer_fk('documentos_evento_respuestas', 'alumno_id', 'alumnos', 'cascade');
select _rehacer_fk('mandatos_sepa', 'firmado_por', 'adultos', 'set null');
select _rehacer_fk('eventos', 'created_by', 'adultos', 'set null');
select _rehacer_fk('documentos', 'created_by', 'adultos', 'set null');

drop function _rehacer_fk(text, text, text, text);

-- 5. SEGURIDAD: un socio solo puede tocar sus datos "de ficha".
--    Antes, desde la consola del navegador, un socio podía ponerse
--    role = 'admin' a sí mismo, o pasar su cuenta de 'baja' a 'activa'.
--    Las funciones de Netlify (Service Role, auth.uid() = null) y los
--    admins no se ven afectados.
create or replace function proteger_campos_socio()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.estado is distinct from old.estado and new.estado <> 'baja' then
    raise exception 'Solo el AMPA puede cambiar el estado de la cuenta.';
  end if;
  if new.numero_secuencial is distinct from old.numero_secuencial
     or new.anio_ultima_cuota is distinct from old.anio_ultima_cuota
     or new.codigo_asociacion is distinct from old.codigo_asociacion
     or new.motivo_rechazo is distinct from old.motivo_rechazo
     or new.reactivacion_solicitada_en is distinct from old.reactivacion_solicitada_en then
    raise exception 'Solo el AMPA puede cambiar el número de socio o la cuota.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_proteger_campos_socio on socios;
create trigger trg_proteger_campos_socio before update on socios
for each row execute function proteger_campos_socio();

create or replace function proteger_campos_adulto()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.role is distinct from old.role or new.socio_id is distinct from old.socio_id then
    raise exception 'No puedes cambiar el rol ni la familia de un adulto.';
  end if;
  -- El email es también el usuario de acceso: si se cambiara solo aquí,
  -- dejaría de coincidir con el login. Lo cambia el AMPA desde Socios.
  if new.email is distinct from old.email then
    raise exception 'Para cambiar el email de acceso, pídeselo al AMPA.';
  end if;
  -- Si ya fue al comedor lo marca la Junta (o el sorteo): da prioridad en el sorteo
  if new.ya_visito_comedor is distinct from old.ya_visito_comedor then
    raise exception 'Solo la Junta puede cambiar si un adulto ya ha visitado el comedor.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_proteger_campos_adulto on adultos;
create trigger trg_proteger_campos_adulto before update on adultos
for each row execute function proteger_campos_adulto();

-- 6. Admins pueden borrar alumnos (ya podían por la política "for all")
--    y también ver/borrar adultos desde el navegador si hiciera falta.
drop policy if exists "admins borran adultos" on adultos;
create policy "admins borran adultos" on adultos for delete using (is_admin());


-- 6b. Los adultos de una misma familia pueden editar la ficha del otro
--     (antes "Mis datos" mostraba "Guardado ✓" al editar al segundo
--     adulto, pero la base de datos no guardaba nada: solo dejaba editar
--     la fila propia). El trigger del punto 5 sigue impidiendo tocar el
--     rol, la familia o el email de acceso.
drop policy if exists "adultos actualizan a su familia" on adultos;
create policy "adultos actualizan a su familia" on adultos for update
  using (socio_id = mi_socio_id()) with check (socio_id = mi_socio_id());


-- 8. Mandatos SEPA: en una base creada desde schema.sql, la tabla
--    mandatos_sepa se quedaba con su versión ANTIGUA (sin adulto_id,
--    archivo_final_url...), porque la definición nueva usa "if not exists"
--    y se saltaba. Entonces firmar la domiciliación fallaba. Aquí se
--    añaden las columnas que falten, sin tocar los datos.
alter table mandatos_sepa add column if not exists adulto_id uuid references adultos(id) on delete set null;
alter table mandatos_sepa add column if not exists archivo_final_url text;
alter table mandatos_sepa add column if not exists datos_finales jsonb;
alter table mandatos_sepa add column if not exists aviso_diferencias boolean not null default false;
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public'
             and table_name = 'mandatos_sepa' and column_name = 'archivo_url') then
    alter table mandatos_sepa alter column archivo_url drop not null;
  end if;
end $$;
drop policy if exists "socios ven sus propios mandatos" on mandatos_sepa;
create policy "socios ven sus propios mandatos" on mandatos_sepa for select
  using (socio_id = mi_socio_id());


-- 9. Un solo mandato SEPA vigente por socio (la domiciliación es de la
--    familia, no de cada adulto). Si hubiera más de uno vigente, se deja
--    el más reciente y los demás pasan a "sustituido".
update mandatos_sepa m set vigente = false
where vigente and exists (select 1 from mandatos_sepa n
  where n.socio_id = m.socio_id and n.vigente and n.created_at > m.created_at);
create unique index if not exists mandatos_sepa_un_vigente_por_socio
  on mandatos_sepa (socio_id) where vigente;

-- 7. Limpieza: solicitudes de alta vacías creadas por el bug antiguo del
--    email repetido (cuenta "recién creada" sin ningún adulto). No sirven
--    para nada: no tienen datos ni nadie puede entrar con ellas.
delete from socios s
where s.estado = 'recien_creada'
  and not exists (select 1 from adultos a where a.socio_id = s.id);


-- ============================================================
-- (Añadido) Contenido de migracion-libros-uniformes.sql
-- ============================================================
-- ============================================================
-- MIGRACIÓN: lo que aportaban las webs separadas de Libros y
-- Uniformes (ampa-libros-web / ampa-uniformes-web), integrado en el
-- portal. Se puede ejecutar más de una vez sin romper nada.
-- Requiere haber ejecutado antes migracion-gestion-cuentas.sql.
-- ============================================================

-- Pequeña ayuda: cambia la lista de valores permitidos de una columna
-- "estado" sin depender del nombre exacto de su restricción.
create or replace function _cambiar_check_estado(p_tabla text, p_valores text)
returns void language plpgsql as $$
declare v_nombre text;
begin
  for v_nombre in
    select c.conname from pg_constraint c
    where c.conrelid = ('public.' || p_tabla)::regclass and c.contype = 'c'
      and pg_get_constraintdef(c.oid) ilike '%estado%'
  loop
    execute format('alter table %I drop constraint %I', p_tabla, v_nombre);
  end loop;
  execute format('alter table %I add constraint %I check (estado in (%s))', p_tabla, p_tabla || '_estado_check', p_valores);
end;
$$;

-- ************************************************************
-- LIBROS
-- ************************************************************

-- 1. Un mismo título puede servir para VARIOS cursos (ej. Coraline en
--    1º y 2º ESO). Cada curso se guarda como 'Etapa|Curso' ('ESO|1º').
--    etapa/curso se mantienen como el curso "principal" (compatibilidad).
alter table libros_catalogo add column if not exists cursos text[];
update libros_catalogo set cursos = array[etapa || '|' || curso] where cursos is null or cardinality(cursos) = 0;

-- 2. Catálogo real (el de ampa-libros-web). Solo inserta los títulos que
--    todavía no existan (por título, sin distinguir mayúsculas).
insert into libros_catalogo (etapa, curso, cursos, titulo, editorial, isbn, asignatura)
select v.etapa, v.curso, v.cursos, v.titulo, v.editorial, v.isbn, v.asignatura
from (values
  ('Primaria','3º', array['Primaria|3º'], 'Un intruso en mi cuaderno', 'Edelvives', '9788414041079', 'Lengua'),
  ('Primaria','3º', array['Primaria|3º'], 'Lucas se tragó un dragón', 'Edelvives', '9788414060537', 'Lengua'),
  ('Primaria','3º', array['Primaria|3º'], 'Nasreddin - Ten stories', 'Black Cat', '9788853006998', 'Inglés'),
  ('Primaria','4º', array['Primaria|4º'], 'El Colegio de los animales mágicos', 'Edelvives', '9788426398482', 'Lengua'),
  ('Primaria','4º', array['Primaria|4º'], 'El monstruo y la bibliotecaria', 'Edelvives', '9788414052457', 'Lengua'),
  ('Primaria','4º', array['Primaria|4º'], 'The Lighthouse Ghost', 'Black Cat', '9788853018373 / 9788468270623', 'Inglés'),
  ('Primaria','5º', array['Primaria|5º'], 'El ojo que todo lo ve', 'Edelvives', '9788414060629', 'Lengua'),
  ('Primaria','5º', array['Primaria|5º'], 'Aurora y en la hora', 'Edelvives', '9788414033357', 'Lengua'),
  ('Primaria','5º', array['Primaria|5º'], '¿Dónde está Morrison?', 'Edelvives', '9788414010877', 'Lengua'),
  ('Primaria','5º', array['Primaria|5º'], 'The Adventures of Tom Sawyer - versión Life Skills', 'Black Cat', '9788853016294 / 9788468250199', 'Inglés'),
  ('Primaria','6º', array['Primaria|6º'], 'El cartero de Bagdad', 'Edelvives', '9788426372864 / 9788426366252', 'Lengua'),
  ('Primaria','6º', array['Primaria|6º'], 'El secreto de Enola', 'Edelvives', '9788414005576 / 9788414041178', 'Lengua'),
  ('Primaria','6º', array['Primaria|6º'], 'Padres Padrísimos', 'Edelvives', '9788414017883 / 9786077460404', 'Lengua'),
  ('Primaria','6º', array['Primaria|6º'], 'Tales from Camelot', 'Black Cat', '9788853016317', 'Inglés'),
  ('ESO','1º', array['ESO|1º','ESO|2º'], 'Coraline, Neil Gaiman', 'Bloomsbury', '9781408841754', 'Inglés'),
  ('ESO','1º', array['ESO|1º'], 'Unheimliches im Wald', 'Klett', '9783125570061', 'Alemán'),
  ('ESO','2º', array['ESO|2º'], 'Diebstahl im Museum', 'ELI', '9788853628794', 'Alemán'),
  ('ESO','3º', array['ESO|3º','ESO|4º'], 'The curious incident of the dog in the night-time, Mark Haddon', 'Vintage Books', '9780099450252', 'Inglés'),
  ('Bachillerato','1º', array['Bachillerato|1º'], 'The Outsiders, S.E. Hinton', 'Viking Books', '9780142407332', 'Inglés'),
  ('Bachillerato','2º', array['Bachillerato|2º'], 'Persépolis, de Marjane Satrapi', 'Pantheon Books', '9780375714573 / 9788417910143', 'Inglés')
) as v(etapa, curso, cursos, titulo, editorial, isbn, asignatura)
where not exists (select 1 from libros_catalogo l where lower(l.titulo) = lower(v.titulo));

-- 3. Registro de compras (reservado → comprado → obtenido), compartido
--    entre los admins, con quién y cuándo lo registró.
create table if not exists libros_compras (
  id uuid primary key default gen_random_uuid(),
  libro_id uuid not null references libros_catalogo(id) on delete cascade,
  cantidad integer not null check (cantidad > 0),
  estado text not null default 'comprado' check (estado in ('reservado', 'comprado', 'recibido')),
  tienda text,
  coste numeric(10,2) check (coste is null or coste >= 0),
  creado_por uuid references adultos(id) on delete set null,
  creado_por_nombre text,           -- foto del nombre (también para compras importadas)
  actualizado_por_nombre text,
  actualizado_en timestamptz,
  created_at timestamptz not null default now()
);
alter table libros_compras enable row level security;
drop policy if exists "admins gestionan las compras de libros" on libros_compras;
create policy "admins gestionan las compras de libros" on libros_compras for all
  using (is_admin()) with check (is_admin());

-- 4. Entrega física y devolución de cada libro prestado
alter table prestamo_items add column if not exists entregado_en date;
alter table prestamo_items add column if not exists perdido boolean not null default false;
-- (fecha_devolucion ya existía: se rellena al marcarlo devuelto o perdido)

create or replace function prestamo_admin_entrega(p_item_id uuid, p_accion text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_item prestamo_items;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La solicitud no existe.'; end if;
  if v_item.estado <> 'asignado' or v_item.ejemplar_id is null then
    raise exception 'Este libro no tiene ningún ejemplar asignado.';
  end if;

  if p_accion = 'entregar' then
    update prestamo_items set entregado_en = current_date where id = p_item_id;
  elsif p_accion = 'deshacer_entrega' then
    if v_item.fecha_devolucion is not null then raise exception 'Primero deshaz la devolución.'; end if;
    update prestamo_items set entregado_en = null where id = p_item_id;
  elsif p_accion in ('devuelto', 'perdido') then
    if v_item.entregado_en is null then raise exception 'Este libro todavía no se ha entregado.'; end if;
    update prestamo_items set fecha_devolucion = current_date, perdido = (p_accion = 'perdido') where id = p_item_id;
    update libros_ejemplares set estado = case when p_accion = 'perdido' then 'perdido' else 'disponible' end
      where id = v_item.ejemplar_id;
  elsif p_accion = 'deshacer_devolucion' then
    if v_item.fecha_devolucion is null then raise exception 'Este libro no estaba devuelto.'; end if;
    if exists (select 1 from prestamo_items o where o.ejemplar_id = v_item.ejemplar_id and o.id <> p_item_id
               and o.estado = 'asignado' and o.fecha_devolucion is null) then
      raise exception 'Ese ejemplar ya se ha vuelto a prestar a otra familia.';
    end if;
    update prestamo_items set fecha_devolucion = null, perdido = false where id = p_item_id;
    update libros_ejemplares set estado = 'prestado' where id = v_item.ejemplar_id;
  else
    raise exception 'Acción no reconocida.';
  end if;
end;
$$;
grant execute on function prestamo_admin_entrega(uuid, text) to authenticated;

-- Un libro ya entregado a la familia no se puede quitar ni cambiar desde
-- el reparto (hay que registrar antes su devolución).
create or replace function prestamo_admin_asignar(p_item_id uuid, p_ejemplar_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_item prestamo_items;
  v_ejemplar libros_ejemplares;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La solicitud no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: no se puede cambiar.'; end if;

  select * into v_ejemplar from libros_ejemplares where id = p_ejemplar_id;
  if not found then raise exception 'El ejemplar no existe.'; end if;
  if v_ejemplar.libro_id <> v_item.libro_id then raise exception 'Ese ejemplar no es del mismo título que la solicitud.'; end if;
  if v_ejemplar.estado <> 'disponible' and v_item.ejemplar_id is distinct from p_ejemplar_id then
    raise exception 'Ese ejemplar no está disponible.';
  end if;

  if v_item.ejemplar_id is not null and v_item.ejemplar_id <> p_ejemplar_id then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  update libros_ejemplares set estado = 'prestado' where id = p_ejemplar_id;
  update prestamo_items
    set ejemplar_id = p_ejemplar_id, estado = 'asignado', fecha_asignacion = coalesce(fecha_asignacion, current_date)
    where id = p_item_id;
end;
$$;

create or replace function prestamo_admin_quitar(p_item_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_item prestamo_items;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La solicitud no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: registra antes su devolución.'; end if;
  if v_item.ejemplar_id is not null then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  update prestamo_items set ejemplar_id = null, estado = 'no_asignado', fecha_asignacion = null where id = p_item_id;
end;
$$;

create or replace function prestamo_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  if exists (select 1 from prestamo_items where convocatoria_id = p_convocatoria_id and entregado_en is not null) then
    raise exception 'Ya hay libros de esta convocatoria entregados a las familias: el reparto no se puede anular entero.';
  end if;
  update libros_ejemplares set estado = 'disponible'
    where id in (select ejemplar_id from prestamo_items where convocatoria_id = p_convocatoria_id and ejemplar_id is not null);
  update prestamo_items set ejemplar_id = null, estado = 'pendiente', fecha_asignacion = null
    where convocatoria_id = p_convocatoria_id and tipo = 'solicitud';
  update prestamo_convocatorias set estado = 'abierta' where id = p_convocatoria_id;
end;
$$;

-- ************************************************************
-- CONVOCATORIAS (libros y uniformes): cerrar ya, cancelar, finalizar
-- ************************************************************
select _cambiar_check_estado('prestamo_convocatorias', '''abierta'',''repartida'',''cancelada''');
select _cambiar_check_estado('uniformes_convocatorias', '''abierta'',''repartida'',''finalizada'',''cancelada''');

alter table uniformes_convocatorias add column if not exists resumen_reparto jsonb;
alter table uniformes_convocatorias add column if not exists finalizada_en timestamptz;
alter table uniformes_convocatorias add column if not exists finalizada_por text;
alter table prestamo_convocatorias add column if not exists resumen_reparto jsonb;

-- Acciones sobre la convocatoria en marcha (la más reciente):
--   'cerrar'    -> adelanta el cierre del plazo a ahora mismo
--   'cancelar'  -> la archiva sin repartir (los pedidos se conservan)
--   'finalizar' -> (solo uniformes) cierra y guarda en firme un reparto:
--                  ya no se puede tocar y la familia ve su resultado
create or replace function convocatoria_admin_accion(p_tipo text, p_convocatoria_id uuid, p_accion text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_tabla text;
  v_estado text;
  v_nombre text;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  if p_tipo = 'prestamo' then v_tabla := 'prestamo_convocatorias';
  elsif p_tipo = 'uniformes' then v_tabla := 'uniformes_convocatorias';
  else raise exception 'Tipo de convocatoria no válido.'; end if;

  execute format('select estado from %I where id = $1', v_tabla) into v_estado using p_convocatoria_id;
  if v_estado is null then raise exception 'La convocatoria no existe.'; end if;

  if p_accion = 'cerrar' then
    if v_estado <> 'abierta' then raise exception 'Solo se puede cerrar el plazo de una convocatoria abierta.'; end if;
    execute format('update %I set fecha_cierre = now() where id = $1', v_tabla) using p_convocatoria_id;
  elsif p_accion = 'cancelar' then
    if v_estado <> 'abierta' then raise exception 'Solo se puede cancelar una convocatoria que todavía no se ha repartido.'; end if;
    execute format('update %I set estado = ''cancelada'' where id = $1', v_tabla) using p_convocatoria_id;
  elsif p_accion = 'finalizar' and p_tipo = 'uniformes' then
    if v_estado <> 'repartida' then raise exception 'Solo se puede cerrar y guardar una convocatoria ya repartida.'; end if;
    select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
    update uniformes_convocatorias set estado = 'finalizada', finalizada_en = now(), finalizada_por = v_nombre
      where id = p_convocatoria_id;
  else
    raise exception 'Acción no reconocida.';
  end if;
end;
$$;
grant execute on function convocatoria_admin_accion(text, uuid, text) to authenticated;

-- ************************************************************
-- UNIFORMES
-- ************************************************************

-- 5. Stock inicial (el de ampa-uniformes-web). Solo crea las
--    combinaciones que todavía no existan; nunca pisa un stock ya puesto.
insert into prendas_catalogo (tipo, talla, stock)
select v.tipo, v.talla, v.stock from (values
  ('Camiseta','1',1),('Camiseta','2',22),('Camiseta','4',12),('Camiseta','6',3),('Camiseta','8',10),
  ('Camiseta','14',4),('Camiseta','16',2),('Camiseta','20',3),
  ('Sudadera','1',6),('Sudadera','2',26),('Sudadera','3',9),('Sudadera','4',26),('Sudadera','6',12),
  ('Sudadera','8',11),('Sudadera','10',1),('Sudadera','12',1),('Sudadera','14',4),('Sudadera','16',3),('Sudadera','20',1),
  ('Pantalón Corto','1',1),('Pantalón Corto','2',13),('Pantalón Corto','4',6),('Pantalón Corto','6',10),
  ('Pantalón Corto','8',10),('Pantalón Corto','10',1),('Pantalón Corto','14',4),('Pantalón Corto','16',1),
  ('Pantalón Corto','18',1),('Pantalón Corto','20',1),
  ('Pantalón Largo','1',4),('Pantalón Largo','2',23),('Pantalón Largo','3',5),('Pantalón Largo','4',7),
  ('Pantalón Largo','8',9),('Pantalón Largo','10',4),('Pantalón Largo','14',2),('Pantalón Largo','16',2),('Pantalón Largo','18',2),
  ('Baby','1',7),('Baby','2',9),('Baby','4',3),('Baby','6',4)
) as v(tipo, talla, stock)
on conflict (tipo, talla) do nothing;

-- 6. Movimientos de stock: el catálogo ya no se edita número a número,
--    se registra lo que entra o sale (con historial).
create table if not exists prendas_movimientos (
  id uuid primary key default gen_random_uuid(),
  tipo text not null,
  talla text not null,
  cantidad integer not null,            -- positiva = entra, negativa = sale
  stock_resultante integer not null,
  motivo text,
  creado_por_nombre text,
  created_at timestamptz not null default now()
);
alter table prendas_movimientos enable row level security;
drop policy if exists "admins ven los movimientos de prendas" on prendas_movimientos;
create policy "admins ven los movimientos de prendas" on prendas_movimientos for select using (is_admin());

create or replace function uniformes_mover_stock(p_tipo text, p_talla text, p_cantidad integer, p_operacion text, p_motivo text default null)
returns integer
language plpgsql security definer set search_path = public as $$
declare
  v_prenda prendas_catalogo;
  v_delta integer;
  v_nombre text;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  if p_cantidad is null or p_cantidad <= 0 then raise exception 'La cantidad tiene que ser mayor que 0.'; end if;
  if p_operacion not in ('sumar', 'restar') then raise exception 'Operación no válida.'; end if;
  v_delta := case when p_operacion = 'sumar' then p_cantidad else -p_cantidad end;

  select * into v_prenda from prendas_catalogo where tipo = p_tipo and talla = p_talla for update;
  if not found then
    if p_operacion = 'restar' then raise exception 'No hay ninguna % talla % en el catálogo todavía.', p_tipo, p_talla; end if;
    insert into prendas_catalogo (tipo, talla, stock) values (p_tipo, p_talla, p_cantidad) returning * into v_prenda;
  else
    if v_prenda.stock + v_delta < 0 then
      raise exception 'Solo quedan % — no se pueden quitar %.', v_prenda.stock, p_cantidad;
    end if;
    update prendas_catalogo set stock = stock + v_delta where id = v_prenda.id returning * into v_prenda;
  end if;

  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  insert into prendas_movimientos (tipo, talla, cantidad, stock_resultante, motivo, creado_por_nombre)
  values (p_tipo, p_talla, v_delta, v_prenda.stock, nullif(trim(coalesce(p_motivo, '')), ''), v_nombre);
  return v_prenda.stock;
end;
$$;
grant execute on function uniformes_mover_stock(text, text, integer, text, text) to authenticated;

-- 7. Una convocatoria finalizada (cerrada y guardada) ya no se toca
create or replace function _uniformes_comprobar_editable(p_convocatoria_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_estado text;
begin
  select estado into v_estado from uniformes_convocatorias where id = p_convocatoria_id;
  if v_estado = 'finalizada' then
    raise exception 'Esta convocatoria está cerrada y guardada: ya no se puede modificar.';
  end if;
end;
$$;

create or replace function uniformes_admin_asignar(p_alumno_id uuid, p_convocatoria_id uuid, p_prenda_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid;
  v_actual uniformes_pedidos;
  v_stock integer;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);

  select socio_id into v_socio_id from alumnos where id = p_alumno_id;
  if v_socio_id is null then raise exception 'El alumno no existe.'; end if;

  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';
  if found and v_actual.prenda_id = p_prenda_id then return; end if;

  select stock into v_stock from prendas_catalogo where id = p_prenda_id for update;
  if v_stock is null or v_stock < 1 then raise exception 'Esa prenda no tiene stock disponible.'; end if;

  if v_actual.id is not null then
    update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;
    if v_actual.prioridad = 0 then
      delete from uniformes_pedidos where id = v_actual.id;
    else
      update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
    end if;
  end if;

  update prendas_catalogo set stock = stock - 1 where id = p_prenda_id;
  insert into uniformes_pedidos (convocatoria_id, socio_id, alumno_id, prioridad, prenda_id, estado)
  values (p_convocatoria_id, v_socio_id, p_alumno_id, 0, p_prenda_id, 'asignado')
  on conflict (alumno_id, convocatoria_id, prioridad)
  do update set prenda_id = excluded.prenda_id, estado = 'asignado';
end;
$$;

create or replace function uniformes_admin_quitar(p_alumno_id uuid, p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_actual uniformes_pedidos;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';
  if not found then raise exception 'Este alumno no tiene ninguna prenda asignada.'; end if;
  update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;
  if v_actual.prioridad = 0 then
    delete from uniformes_pedidos where id = v_actual.id;
  else
    update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
  end if;
end;
$$;

create or replace function uniformes_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  if (select estado from uniformes_convocatorias where id = p_convocatoria_id) <> 'repartida' then
    raise exception 'Esta convocatoria no está repartida.';
  end if;
  update prendas_catalogo p set stock = stock + x.n
    from (select prenda_id, count(*)::int n from uniformes_pedidos
          where convocatoria_id = p_convocatoria_id and estado = 'asignado' group by prenda_id) x
    where p.id = x.prenda_id;
  delete from uniformes_pedidos where convocatoria_id = p_convocatoria_id and prioridad = 0;
  update uniformes_pedidos set estado = 'pendiente' where convocatoria_id = p_convocatoria_id and prioridad in (1, 2, 3);
  update uniformes_convocatorias set estado = 'abierta', resumen_reparto = null where id = p_convocatoria_id;
end;
$$;

-- 8. Borrar el pedido completo de una familia (spam, duplicado, o porque
--    lo pide). Si algún hijo/a tenía prenda asignada, se devuelve al stock.
create or replace function uniformes_admin_borrar_pedido(p_socio_id uuid, p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  update prendas_catalogo p set stock = stock + x.n
    from (select prenda_id, count(*)::int n from uniformes_pedidos
          where convocatoria_id = p_convocatoria_id and socio_id = p_socio_id and estado = 'asignado' group by prenda_id) x
    where p.id = x.prenda_id;
  delete from uniformes_pedidos where convocatoria_id = p_convocatoria_id and socio_id = p_socio_id;
end;
$$;
grant execute on function uniformes_admin_borrar_pedido(uuid, uuid) to authenticated;

drop function _cambiar_check_estado(text, text);

-- ======== migracion-fusionar-libros-repetidos.sql ========
-- ============================================================
-- Fusiona títulos repetidos del catálogo de libros.
--
-- Antes un mismo libro usado en varios cursos (p. ej. Coraline en 1º y
-- 2º ESO) se daba de alta una vez por curso. Ahora un título puede tener
-- varios cursos, así que se deja UNO solo por título con todos sus
-- cursos, y sus ejemplares, peticiones y compras pasan a ese registro.
--
-- Se puede ejecutar varias veces: si no hay repetidos, no hace nada.
-- ============================================================
do $$
declare
  g record;
  v_quedan uuid;
  v_sobran uuid[];
begin
  for g in
    select lower(btrim(titulo)) as clave, array_agg(id order by created_at, id) as ids
    from libros_catalogo
    group by lower(btrim(titulo))
    having count(*) > 1
  loop
    v_quedan := g.ids[1];
    v_sobran := g.ids[2:];

    -- todos los cursos de los repetidos, sin duplicar
    update libros_catalogo l set cursos = (
      select array_agg(distinct c order by c)
      from libros_catalogo x, unnest(coalesce(x.cursos, array[x.etapa || '|' || x.curso])) c
      where x.id = any(g.ids)
    ) where l.id = v_quedan;

    update libros_ejemplares set libro_id = v_quedan where libro_id = any(v_sobran);
    update prestamo_items    set libro_id = v_quedan where libro_id = any(v_sobran);
    update libros_compras    set libro_id = v_quedan where libro_id = any(v_sobran);
    delete from libros_catalogo where id = any(v_sobran);

    update libros_catalogo
      set stock = (select count(*) from libros_ejemplares where libro_id = v_quedan and estado <> 'baja')
      where id = v_quedan;

    raise notice 'Fusionado: % (% registros en 1)', g.clave, cardinality(g.ids);
  end loop;
end;
$$;

-- Comprobación: debe salir vacío
select titulo, count(*) from libros_catalogo group by titulo having count(*) > 1;

-- A partir de ahora no se puede repetir un título (en vez de eso se
-- marcan varios cursos en el mismo título).
create unique index if not exists libros_catalogo_titulo_unico on libros_catalogo (lower(btrim(titulo)));

-- ======== migracion-portada.sql ========
-- ============================================================
-- Portada nueva: pie de foto en el carrusel y vídeos gestionables.
-- Se puede ejecutar varias veces sin problema.
-- ============================================================

-- Texto bajo cada foto del carrusel de portada (ej. "Chocolatada de Navidad 2025")
alter table fotos_carrusel add column if not exists pie text;

-- Vídeos de la portada (enlaces de YouTube; pueden ser vídeos ocultos)
create table if not exists videos_portada (
  id uuid primary key default gen_random_uuid(),
  titulo text not null,
  youtube_id text not null,
  orden integer not null default 0,
  created_at timestamptz not null default now()
);
alter table videos_portada enable row level security;

drop policy if exists "todos ven los videos de portada" on videos_portada;
create policy "todos ven los videos de portada" on videos_portada for select using (true);

drop policy if exists "admins gestionan los videos de portada" on videos_portada;
create policy "admins gestionan los videos de portada" on videos_portada for all
  using (is_admin()) with check (is_admin());

-- ======== migracion-eventos-v2.sql ========
-- ============================================================
-- Eventos v2: lo que necesitan Chocolatada, Cabalgata, Talleres,
-- Barbacoa y Visita al Comedor tal como los describió la Junta.
-- Se puede ejecutar varias veces sin problema.
-- ============================================================

-- 1. Opciones nuevas del evento ---------------------------------------------
alter table eventos add column if not exists pide_alergias boolean not null default false;
-- Voluntariado: 'no', 'adultos' (solo adultos) o 'adultos_y_ninos'
-- (adultos solos, o adultos con alumnos de su familia; nunca alumnos solos)
alter table eventos add column if not exists voluntariado_modo text not null default 'no';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'eventos_voluntariado_modo_check') then
    alter table eventos add constraint eventos_voluntariado_modo_check
      check (voluntariado_modo in ('no', 'adultos', 'adultos_y_ninos'));
  end if;
end $$;
update eventos set voluntariado_modo = 'adultos_y_ninos'
  where voluntariado_habilitado = true and voluntariado_modo = 'no';
-- Si una familia apunta alumnos sin ningún adulto suyo, tienen que ir con
-- un adulto socio de otra familia ya apuntado (Chocolatada)
alter table eventos add column if not exists alumnos_requieren_adulto boolean not null default false;
-- Pregunta extra para cada alumno (ej. "¿Cómo llega?" Directo de clase /
-- Pasa antes por Patines)
alter table eventos add column if not exists pregunta_extra text;
alter table eventos add column if not exists pregunta_opciones text[];
-- No socios: solo pueden apuntarse a las subactividades (Barbacoa)
alter table eventos add column if not exists publico_solo_actividades boolean not null default false;
-- Aviso que ven los no socios (ej. "Tenéis que pagar la entrada de la Barbacoa")
alter table eventos add column if not exists aviso_no_socios text;

-- 2. Datos nuevos de cada inscripción ---------------------------------------
alter table evento_inscripciones add column if not exists apellidos_invitado text;
alter table evento_inscripciones add column if not exists edad integer;
alter table evento_inscripciones add column if not exists dni_invitado text;
alter table evento_inscripciones add column if not exists tiene_alergias boolean;
alter table evento_inscripciones add column if not exists alergias text;
alter table evento_inscripciones add column if not exists responsable_nombre text;
-- Adulto socio de otra familia que acompaña al alumno (Chocolatada)
alter table evento_inscripciones add column if not exists responsable_adulto_id uuid references adultos(id) on delete set null;
alter table evento_inscripciones add column if not exists respuesta_extra text;
-- Alumno externo (formulario público de talleres)
alter table evento_inscripciones add column if not exists alumno_nombre text;
alter table evento_inscripciones add column if not exists alumno_apellidos text;
alter table evento_inscripciones add column if not exists alumno_etapa text;
alter table evento_inscripciones add column if not exists alumno_curso text;

-- Documentos firmados por adultos no socios (acompañantes de la Cabalgata)
alter table documentos_evento_respuestas add column if not exists evento_inscripcion_id uuid
  references evento_inscripciones(id) on delete cascade;

-- 3. Plazas: solo cuentan los asistentes (no voluntarios) ------------------
create or replace function evento_plazas_disponibles(p_evento_id uuid)
returns integer language sql security definer set search_path = public stable as $$
  select case when e.aforo_total is null then null
    else e.aforo_total - (select count(*) from evento_inscripciones i
      where i.evento_id = p_evento_id and i.actividad_id is null and not i.es_voluntario)::integer
  end
  from eventos e where e.id = p_evento_id;
$$;
grant execute on function evento_plazas_disponibles(uuid) to authenticated, anon;

create or replace function actividad_plazas_disponibles(p_actividad_id uuid)
returns integer language sql security definer set search_path = public stable as $$
  select case when a.aforo is null then null
    else a.aforo - (select count(*) from evento_inscripciones i
      where i.actividad_id = p_actividad_id and not i.es_voluntario)::integer
  end
  from evento_actividades a where a.id = p_actividad_id;
$$;
grant execute on function actividad_plazas_disponibles(uuid) to authenticated, anon;

-- 4. Reglas de inscripción, comprobadas en la base de datos ---------------
--    (la página guía al usuario, pero esto es lo que de verdad lo impide)
create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    if new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario;
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto' and not i.es_voluntario
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_eventos_validar_inscripcion on evento_inscripciones;
create trigger trg_eventos_validar_inscripcion
before insert on evento_inscripciones
for each row execute function eventos_validar_inscripcion();

-- 5. Al quitar a alguien del evento, se le quita también de sus
--    subactividades -------------------------------------------------------
create or replace function eventos_quitar_subactividades()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.actividad_id is null and not old.es_voluntario and old.tipo_miembro in ('adulto', 'alumno') then
    delete from evento_inscripciones i
    where i.evento_id = old.evento_id and i.actividad_id is not null and not i.es_voluntario
      and ((old.tipo_miembro = 'adulto' and i.adulto_id = old.adulto_id)
        or (old.tipo_miembro = 'alumno' and i.alumno_id = old.alumno_id));
  end if;
  return old;
end;
$$;

drop trigger if exists trg_eventos_quitar_subactividades on evento_inscripciones;
create trigger trg_eventos_quitar_subactividades
after delete on evento_inscripciones
for each row execute function eventos_quitar_subactividades();

-- 6. Inscripción de familias no socias desde la web pública, de una vez
--    (evento + subactividades): si algo falla, no se guarda nada.
create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
begin
  select publico_solo_actividades into v_solo from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, tiene_alergias, alergias, respuesta_extra)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra')
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, respuesta_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra')
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;
grant execute on function evento_inscribir_publico(uuid, jsonb, uuid[]) to anon, authenticated;

-- 7. Premios de concursos y torneos ---------------------------------------
--    (de un evento o de una de sus subactividades; el ganador se escribe
--    cuando se sabe y entonces se muestra)
create table if not exists evento_premios (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  actividad_id uuid references evento_actividades(id) on delete cascade,
  puesto text not null,            -- "1er premio", "Mención especial"...
  premio text,                     -- "Lote de libros", "Trofeo"...
  ganador text,                    -- se rellena al final
  orden integer not null default 0,
  created_at timestamptz not null default now()
);
alter table evento_premios enable row level security;
drop policy if exists "todos ven los premios de eventos visibles" on evento_premios;
create policy "todos ven los premios de eventos visibles" on evento_premios for select
  using (exists (select 1 from eventos e where e.id = evento_id and (e.activo or is_admin())));
drop policy if exists "admins gestionan los premios" on evento_premios;
create policy "admins gestionan los premios" on evento_premios for all
  using (is_admin()) with check (is_admin());

-- 8. Concurso literario: el texto puede entregarse en Word (.docx) --------
--    El archivo se guarda con un nombre al azar (sin datos de la familia)
--    para que el jurado no sepa de quién es.
alter table concurso_envios add column if not exists archivo_path text;
-- Datos del Word o de cómo se escribió en la web (tiempo de edición,
-- veces guardado, texto pegado...). Solo orientan al jurado; no incluyen
-- el autor del archivo para no romper el anonimato.
alter table concurso_envios add column if not exists metadatos jsonb;
insert into storage.buckets (id, name, public) values ('concursos', 'concursos', false) on conflict (id) do nothing;
drop policy if exists "socios suben textos de concurso" on storage.objects;
create policy "socios suben textos de concurso" on storage.objects for insert
  with check (bucket_id = 'concursos' and auth.uid() is not null);
drop policy if exists "admins leen textos de concurso" on storage.objects;
create policy "admins leen textos de concurso" on storage.objects for select
  using (bucket_id = 'concursos' and is_admin());

drop function if exists concurso_enviar_texto(uuid, text, uuid);
drop function if exists concurso_enviar_texto(uuid, text, uuid, text);
create or replace function concurso_enviar_texto(p_evento_id uuid, p_texto text, p_alumno_id uuid, p_archivo_path text default null, p_metadatos jsonb default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid := mi_socio_id();
  v_envio_id uuid;
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;
  if p_alumno_id is null then
    raise exception 'Tienes que indicar a nombre de qué alumno/a envías el texto.';
  end if;
  if not exists (select 1 from alumnos where id = p_alumno_id and socio_id = v_socio_id) then
    raise exception 'Ese alumno/a no pertenece a tu familia.';
  end if;
  if coalesce(length(trim(p_texto)), 0) = 0 and p_archivo_path is null then
    raise exception 'Escribe el texto o sube el documento de Word.';
  end if;
  if p_archivo_path is not null and p_archivo_path not like p_evento_id::text || '/%' then
    raise exception 'El archivo no corresponde a este concurso.';
  end if;
  if exists (select 1 from eventos where id = p_evento_id and fecha_cierre_inscripcion is not null and now() >= fecha_cierre_inscripcion) then
    raise exception 'El plazo del concurso está cerrado.';
  end if;
  if exists (
    select 1 from concurso_identidades ci
    join concurso_envios ce on ce.id = ci.envio_id
    where ce.evento_id = p_evento_id and ci.alumno_id = p_alumno_id
  ) then
    raise exception 'Este alumno/a ya ha enviado un texto para este concurso.';
  end if;

  insert into concurso_envios (evento_id, texto, archivo_path, metadatos) values (p_evento_id, coalesce(p_texto, ''), p_archivo_path, p_metadatos)
  returning id into v_envio_id;

  insert into concurso_identidades (envio_id, socio_id, alumno_id)
  values (v_envio_id, v_socio_id, p_alumno_id);

  return v_envio_id;
end;
$$;
grant execute on function concurso_enviar_texto(uuid, text, uuid, text, jsonb) to authenticated;


-- 9. Buscar el adulto socio de otra familia que acompaña a unos alumnos
--    (por número de socio y nombre). Solo dice si existe y si ya está
--    apuntado a ese evento; no devuelve más datos de esa familia.
create or replace function evento_buscar_acompanante(p_evento_id uuid, p_numero text, p_nombre text)
returns table (adulto_id uuid, nombre text)
language plpgsql security definer set search_path = public as $$
declare
  v_mio uuid := mi_socio_id();
  v_num text := regexp_replace(coalesce(p_numero, ''), '\D', '', 'g');
  v_nombre text := lower(translate(btrim(coalesce(p_nombre, '')), 'áéíóúüñÁÉÍÓÚÜÑ', 'aeiouunaeiouun'));
  v_socio uuid;
  v_adulto adultos%rowtype;
begin
  if v_mio is null then raise exception 'Tienes que entrar con tu cuenta de socio.'; end if;
  if v_num = '' or length(v_nombre) < 2 then raise exception 'Escribe el número de socio y el nombre del adulto.'; end if;
  select id into v_socio from socios
    where estado = 'activa' and (numero_socio_completo = v_num or (length(v_num) <= 4 and numero_secuencial = lpad(v_num, 4, '0')))
    limit 1;
  if v_socio is null then raise exception 'No hay ningún socio activo con el número %.', p_numero; end if;
  if v_socio = v_mio then raise exception 'Ese es tu propio número de socio: apunta a un adulto de tu familia.'; end if;
  select a.* into v_adulto from adultos a
    where a.socio_id = v_socio
      and (lower(translate(a.nombre || ' ' || a.apellidos, 'áéíóúüñÁÉÍÓÚÜÑ', 'aeiouunaeiouun')) like '%' || v_nombre || '%'
        or v_nombre like lower(translate(a.nombre, 'áéíóúüñÁÉÍÓÚÜÑ', 'aeiouunaeiouun')) || '%')
    limit 1;
  if v_adulto.id is null then raise exception 'En el socio nº % no hay ningún adulto con ese nombre.', p_numero; end if;
  if not exists (select 1 from evento_inscripciones i where i.evento_id = p_evento_id and i.actividad_id is null
                 and i.tipo_miembro = 'adulto' and i.adulto_id = v_adulto.id) then
    raise exception '% todavía no está apuntado/a a este evento. Tiene que apuntarse antes.', v_adulto.nombre;
  end if;
  return query select v_adulto.id, v_adulto.nombre || ' ' || v_adulto.apellidos;
end;
$$;
grant execute on function evento_buscar_acompanante(uuid, text, text) to authenticated;

-- 10. Tipo de evento: cada tipo fija sus reglas y no se pueden cambiar
--     (p. ej. en la Barbacoa solo se apuntan alumnos, nunca adultos).
alter table eventos add column if not exists plantilla text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'eventos_plantilla_check') then
    alter table eventos add constraint eventos_plantilla_check check (plantilla is null or plantilla in
      ('chocolatada', 'cabalgata', 'juegos', 'taller', 'barbacoa', 'comedor', 'concurso', 'informativo'));
  end if;
end $$;

create or replace function eventos_aplicar_tipo()
returns trigger language plpgsql as $$
begin
  if new.plantilla is null then return new; end if;
  -- Por defecto, con inscripción normal
  if new.plantilla not in ('concurso', 'informativo') then
    new.sin_inscripcion := false; new.usa_concurso_texto := false;
  end if;
  if new.plantilla in ('juegos', 'taller', 'barbacoa', 'concurso') then
    new.tipo_elegibilidad := 'alumnos';
    if new.elegibilidad_modo is null then new.elegibilidad_modo := 'curso'; end if;
  end if;
  case new.plantilla
    when 'chocolatada' then
      new.tipo_elegibilidad := 'toda_familia'; new.pide_alergias := true; new.alumnos_requieren_adulto := true;
      new.permite_invitados := true; new.abierto_no_socios := false; new.publico_solo_actividades := false;
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
    when 'cabalgata' then
      new.tipo_elegibilidad := 'toda_familia'; new.metodo_asignacion := 'sorteo';
      new.requiere_pareja_adulto_alumno := true; new.usa_prioridad_historial := false;
    when 'juegos', 'taller' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      if new.voluntariado_modo = 'adultos_y_ninos' then new.voluntariado_modo := 'adultos'; end if;
    when 'barbacoa' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      new.voluntariado_modo := 'adultos_y_ninos'; new.voluntariado_habilitado := true;
      new.permite_invitados := false;
      if new.abierto_no_socios then new.publico_solo_actividades := true; end if;
      -- Sin cursos marcados = todos los alumnos del colegio
      if new.elegibilidad_modo = 'curso' and (new.cursos_permitidos is null or jsonb_array_length(new.cursos_permitidos) = 0) then
        new.cursos_permitidos := (select jsonb_agg(jsonb_build_object('etapa', e, 'curso', c)) from (values
          ('Infantil','0 años'),('Infantil','1 año'),('Infantil','2 años'),('Infantil','3 años'),
          ('Primaria','1º'),('Primaria','2º'),('Primaria','3º'),('Primaria','4º'),('Primaria','5º'),('Primaria','6º'),
          ('ESO','1º'),('ESO','2º'),('ESO','3º'),('ESO','4º'),('Bachillerato','1º'),('Bachillerato','2º')) v(e, c));
      end if;
    when 'comedor' then
      new.tipo_elegibilidad := 'adultos'; new.metodo_asignacion := 'sorteo';
      new.usa_prioridad_historial := true; new.requiere_pareja_adulto_alumno := false;
    when 'concurso' then
      new.usa_concurso_texto := true; new.sin_inscripcion := false;
    when 'informativo' then
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
    else null;
  end case;
  return new;
end;
$$;
drop trigger if exists trg_eventos_aplicar_tipo on eventos;
create trigger trg_eventos_aplicar_tipo before insert or update on eventos
for each row execute function eventos_aplicar_tipo();

-- ======== migracion-panel-junta.sql ========
-- ============================================================
-- Panel de la Junta: los mensajes de las familias se pueden marcar como
-- atendidos. Se puede ejecutar varias veces sin problema.
-- ============================================================
alter table comentarios add column if not exists atendido boolean not null default false;
drop policy if exists "admins marcan comentarios atendidos" on comentarios;
create policy "admins marcan comentarios atendidos" on comentarios for update
  using (is_admin()) with check (is_admin());

-- ===================== MOCHILA v2 (copia de migracion-mochila-v2.sql) =====================
-- ==================================================================
-- MOCHILA JUGONA v2 (ejecutar después de migracion-mochila.sql)
--
-- Lista de espera con puestos 1, 2, 3... El puesto 1 es el siguiente.
-- Estado de cada familia:
--   espera    -> en la lista de espera
--   asignada  -> la Junta le ha dado su turno («Entregar mochila»):
--                tiene 24 h para pulsar «La queremos» o «Esperar una
--                semana más»; si no, el cron la quita de la lista
--   la_tiene  -> la tiene en casa (hasta que la Junta pulsa
--                «Mochila devuelta», que la quita y la lista sube)
-- Solo puede haber una familia «asignada» o «la_tiene», y siempre en el
-- puesto 1. Los emails los mandan las funciones de Netlify.
-- Se puede ejecutar varias veces.
-- ==================================================================

-- 1. Estado y puestos ------------------------------------------------------
alter table mochila_cola add column if not exists estado text not null default 'espera';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'mochila_cola_estado_check') then
    alter table mochila_cola add constraint mochila_cola_estado_check check (estado in ('espera', 'asignada', 'la_tiene'));
  end if;
end $$;

-- Puesto único, pero comprobado al final de cada operación (así se
-- pueden mover varias familias a la vez sin choques intermedios)
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'mochila_cola_posicion_unica') then
    drop index if exists mochila_cola_posicion_unica;
  end if;
end $$;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'mochila_cola_posicion_unica') then
    alter table mochila_cola add constraint mochila_cola_posicion_unica unique (posicion) deferrable initially deferred;
  end if;
end $$;

-- Como mucho una familia con turno o con la mochila
create unique index if not exists mochila_cola_un_turno on mochila_cola ((true)) where estado <> 'espera';

-- Datos del modelo anterior: quien tenía la mochila (puesto 0) pasa a
-- «la_tiene» en el puesto 1; el resto queda en espera y sin aviso.
do $$
begin
  if exists (select 1 from mochila_cola where posicion = 0) then
    update mochila_cola set estado = 'la_tiene' where posicion = 0;
    update mochila_cola set estado = 'espera', notificado_en = null where posicion > 0;
  end if;
end $$;

-- Deja los puestos seguidos: 1, 2, 3...
create or replace function mochila_compactar()
returns void language plpgsql security definer set search_path = public as $$
begin
  set constraints mochila_cola_posicion_unica deferred;
  update mochila_cola c set posicion = r.n
  from (select id, row_number() over (order by posicion, created_at) as n from mochila_cola) r
  where c.id = r.id and c.posicion <> r.n;
end;
$$;
revoke all on function mochila_compactar() from public, anon, authenticated;
select mochila_compactar();

-- Cualquier borrado (también desde Supabase a mano) deja la lista sin huecos
create or replace function mochila_compactar_tras_borrar()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform mochila_compactar();
  return null;
end;
$$;
drop trigger if exists mochila_cola_compactar on mochila_cola;
create trigger mochila_cola_compactar after delete on mochila_cola
  for each statement execute function mochila_compactar_tras_borrar();

-- 2. Juegos de la mochila ---------------------------------------------------
create table if not exists mochila_juegos (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  descripcion text,
  edad text,
  foto_url text,
  orden integer not null default 0,
  created_at timestamptz not null default now()
);
alter table mochila_juegos enable row level security;
drop policy if exists "todos ven los juegos de la mochila" on mochila_juegos;
create policy "todos ven los juegos de la mochila" on mochila_juegos for select using (true);
drop policy if exists "admins gestionan los juegos de la mochila" on mochila_juegos;
create policy "admins gestionan los juegos de la mochila" on mochila_juegos for all
  using (is_admin()) with check (is_admin());

insert into storage.buckets (id, name, public) values ('mochila-juegos', 'mochila-juegos', true)
  on conflict (id) do nothing;
drop policy if exists "lectura publica fotos juegos mochila" on storage.objects;
create policy "lectura publica fotos juegos mochila" on storage.objects for select
  using (bucket_id = 'mochila-juegos');
drop policy if exists "admins suben fotos juegos mochila" on storage.objects;
create policy "admins suben fotos juegos mochila" on storage.objects for insert
  with check (bucket_id = 'mochila-juegos' and is_admin());
drop policy if exists "admins borran fotos juegos mochila" on storage.objects;
create policy "admins borran fotos juegos mochila" on storage.objects for delete
  using (bucket_id = 'mochila-juegos' and is_admin());

-- 3. Lo que ve cualquiera: cuántas familias esperan y si está prestada ----
create or replace function mochila_cola_length()
returns integer language sql security definer set search_path = public stable as $$
  select count(*)::integer from mochila_cola where estado <> 'la_tiene';
$$;
grant execute on function mochila_cola_length() to authenticated, anon;

-- 4. Lo que ve una familia de su propia situación --------------------------
create or replace function mochila_mi_estado()
returns jsonb language plpgsql security definer set search_path = public stable as $$
declare
  e mochila_cola;
  v_esperan integer;
  v_prestada boolean;
begin
  select count(*) filter (where estado <> 'la_tiene'), bool_or(estado = 'la_tiene')
    into v_esperan, v_prestada from mochila_cola;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then
    return jsonb_build_object('apuntada', false, 'esperan', v_esperan, 'prestada', coalesce(v_prestada, false));
  end if;
  return jsonb_build_object(
    'apuntada', true,
    'estado', e.estado,
    -- puesto en la lista de espera (sin contar a quien tiene la mochila)
    'puesto', e.posicion - case when coalesce(v_prestada, false) and e.estado <> 'la_tiene' then 1 else 0 end,
    'esperan', v_esperan,
    'prestada', coalesce(v_prestada, false),
    'hay_detras', exists (select 1 from mochila_cola where posicion > e.posicion),
    'notificado_en', e.notificado_en,
    'fecha_entrega', e.fecha_entrega,
    'fecha_devolucion_prevista', e.fecha_devolucion_prevista
  );
end;
$$;
grant execute on function mochila_mi_estado() to authenticated;

-- 5. Familia: «La queremos» ------------------------------------------------
create or replace function mochila_confirmar()
returns void language plpgsql security definer set search_path = public as $$
declare e mochila_cola;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found or e.estado <> 'asignada' then
    raise exception 'Ahora mismo no tenéis turno para la mochila.';
  end if;
  update mochila_cola set estado = 'la_tiene', fecha_entrega = current_date,
    fecha_devolucion_prevista = current_date + 7
  where id = e.id;
end;
$$;
grant execute on function mochila_confirmar() to authenticated;

-- 6. Familia: «Esperar una semana más» ---------------------------------------
--    Cambia el puesto con la familia de detrás, que recibe el turno.
--    Devuelve el id de la familia a la que hay que mandar el email.
create or replace function mochila_esperar_semana()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; s mochila_cola;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found or e.estado <> 'asignada' then
    raise exception 'Ahora mismo no tenéis turno para la mochila.';
  end if;
  select * into s from mochila_cola where posicion > e.posicion order by posicion limit 1;
  if not found then
    raise exception 'No hay más familias en la lista: no se puede pasar el turno.';
  end if;
  update mochila_cola set posicion = s.posicion, estado = 'espera', notificado_en = null where id = e.id;
  update mochila_cola set posicion = e.posicion, estado = 'asignada', notificado_en = now() where id = s.id;
  return s.id;
end;
$$;
grant execute on function mochila_esperar_semana() to authenticated;

-- 7. Familia: desapuntarse -----------------------------------------------------
--    La lista sube un puesto. Si tenía el turno, pasa a la siguiente
--    familia (devuelve su id para mandarle el email).
create or replace function mochila_desapuntarse()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then raise exception 'No estáis en la lista de la mochila.'; end if;
  if e.estado = 'la_tiene' then
    raise exception 'Tenéis la mochila en casa: devolvedla a la Junta antes de desapuntaros.';
  end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  if e.estado = 'asignada' then
    select id into v_sig from mochila_cola where posicion = 1;
    if v_sig is not null then
      update mochila_cola set estado = 'asignada', notificado_en = now() where id = v_sig;
    end if;
  end if;
  return v_sig;
end;
$$;
grant execute on function mochila_desapuntarse() to authenticated;

-- 8. Junta: «Entregar mochila» = dar el turno al puesto 1 ----------------------
create or replace function mochila_admin_entregar()
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  if exists (select 1 from mochila_cola where estado = 'la_tiene') then
    raise exception 'La mochila no ha vuelto todavía: marca antes «Mochila devuelta».';
  end if;
  if exists (select 1 from mochila_cola where estado = 'asignada') then
    raise exception 'Ya hay una familia con el turno, esperando su respuesta.';
  end if;
  select id into v_id from mochila_cola where posicion = 1;
  if v_id is null then raise exception 'No hay ninguna familia en la lista.'; end if;
  update mochila_cola set estado = 'asignada', notificado_en = now() where id = v_id;
  return v_id;
end;
$$;
grant execute on function mochila_admin_entregar() to authenticated;

-- 9. Junta: «Mochila devuelta» -------------------------------------------------
--    Se guarda en el historial, se quita de la lista y todos suben un puesto.
create or replace function mochila_admin_devuelto(p_fecha_devolucion date default current_date)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  e mochila_cola; v_nombre text; v_numero text; v_hist uuid;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'la_tiene';
  if not found then raise exception 'Ninguna familia tiene la mochila ahora mismo.'; end if;
  if e.tipo = 'socio' then
    select s.numero_socio_completo, a.nombre || ' ' || a.apellidos into v_numero, v_nombre
    from socios s join adultos a on a.socio_id = s.id where s.id = e.socio_id order by a.created_at limit 1;
  else
    v_nombre := e.nombre_contacto;
  end if;
  insert into mochila_historial (tipo, socio_id, numero_socio_completo, nombre_familia, fecha_entrega, fecha_devolucion)
  values (e.tipo, e.socio_id, v_numero, coalesce(v_nombre, '(sin nombre)'), coalesce(e.fecha_entrega, p_fecha_devolucion), p_fecha_devolucion)
  returning id into v_hist;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  return v_hist;
end;
$$;
grant execute on function mochila_admin_devuelto(date) to authenticated;

-- 10. Junta: «Editar lista» (nuevo orden; las familias que no vengan en
--     la lista se eliminan). Quien tiene la mochila sigue siempre primera.
--     Si la familia con turno deja de estar la primera, pierde el turno
--     (la Junta vuelve a pulsar «Entregar mochila»).
create or replace function mochila_admin_guardar_lista(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
declare v_tiene uuid;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  p_ids := coalesce(p_ids, '{}');
  select id into v_tiene from mochila_cola where estado = 'la_tiene';
  if v_tiene is not null and (array_length(p_ids, 1) is null or p_ids[1] <> v_tiene) then
    raise exception 'La familia que tiene la mochila no se puede mover ni quitar: márcala antes como devuelta.';
  end if;
  if exists (select 1 from unnest(p_ids) x where not exists (select 1 from mochila_cola c where c.id = x)) then
    raise exception 'La lista ha cambiado mientras la editabas. Recarga la página.';
  end if;
  delete from mochila_cola where not (id = any(p_ids));
  set constraints mochila_cola_posicion_unica deferred;
  update mochila_cola c set posicion = o.n
  from unnest(p_ids) with ordinality as o(id, n) where c.id = o.id;
  update mochila_cola set estado = 'espera', notificado_en = null where estado = 'asignada' and posicion <> 1;
end;
$$;
grant execute on function mochila_admin_guardar_lista(uuid[]) to authenticated;

-- 11. Cron: a las 24 h sin respuesta, la familia sale de la lista y el
--     turno pasa a la siguiente (devuelve su id para el email).
--     Solo lo llama la función programada de Netlify (service role).
create or replace function mochila_caducar_turno()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'asignada' and notificado_en < now() - interval '24 hours';
  if not found then return null; end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  select id into v_sig from mochila_cola where posicion = 1;
  if v_sig is not null then
    update mochila_cola set estado = 'asignada', notificado_en = now() where id = v_sig;
  end if;
  return v_sig;
end;
$$;
revoke all on function mochila_caducar_turno() from public, anon, authenticated;

-- 12. Funciones del modelo anterior que ya no se usan
drop function if exists mochila_posponer(uuid);
drop function if exists mochila_admin_pasar_semana();
drop function if exists mochila_salir(uuid);
drop function if exists mochila_admin_entregar(date);

-- ===================== DATOS DE FAMILIA (copia de migracion-datos-familia.sql) =====================
-- ==================================================================
-- DATOS DE LA FAMILIA REVISADOS + CABALGATA POR EDAD
--  * Las familias (p. ej. las importadas) tienen que revisar y confirmar
--    etapa, curso y aula de cada alumno en «Mis datos» antes de poder
--    apuntarse a eventos. Cada 31 de julio se vuelve a pedir.
--  * La Cabalgata es solo para alumnos de 6 a 12 años (edad el día de la
--    cabalgata), no por curso.
--  * Infantil llega hasta 5 años.
-- Ejecutar después de migracion-eventos-v2.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table socios add column if not exists datos_revisados_en timestamptz;

-- La familia confirma sus datos: todos sus alumnos tienen que tener
-- etapa, curso y aula
create or replace function confirmar_datos_familia()
returns void language plpgsql security definer set search_path = public as $$
declare v_socio uuid := mi_socio_id(); v_faltan text;
begin
  if v_socio is null then raise exception 'No se pudo identificar tu cuenta de socio.'; end if;
  select string_agg(nombre, ', ' order by nombre) into v_faltan from alumnos
  where socio_id = v_socio and (coalesce(btrim(etapa), '') = '' or coalesce(btrim(curso), '') = '' or coalesce(btrim(aula), '') = '');
  if v_faltan is not null then
    raise exception 'Falta la etapa, el curso o el aula de: %.', v_faltan;
  end if;
  update socios set datos_revisados_en = now() where id = v_socio;
end;
$$;
grant execute on function confirmar_datos_familia() to authenticated;

create or replace function eventos_aplicar_tipo()
returns trigger language plpgsql as $$
begin
  if new.plantilla is null then return new; end if;
  -- Por defecto, con inscripción normal
  if new.plantilla not in ('concurso', 'informativo') then
    new.sin_inscripcion := false; new.usa_concurso_texto := false;
  end if;
  if new.plantilla in ('juegos', 'taller', 'barbacoa', 'concurso') then
    new.tipo_elegibilidad := 'alumnos';
    if new.elegibilidad_modo is null then new.elegibilidad_modo := 'curso'; end if;
  end if;
  case new.plantilla
    when 'chocolatada' then
      new.tipo_elegibilidad := 'toda_familia'; new.pide_alergias := true; new.alumnos_requieren_adulto := true;
      new.permite_invitados := true; new.abierto_no_socios := false; new.publico_solo_actividades := false;
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
    when 'cabalgata' then
      new.tipo_elegibilidad := 'toda_familia'; new.metodo_asignacion := 'sorteo';
      new.requiere_pareja_adulto_alumno := true; new.usa_prioridad_historial := false;
      -- Solo alumnos de 6 a 12 años (edad el día de la cabalgata), no por curso
      new.elegibilidad_modo := 'edad'; new.edad_min := 6; new.edad_max := 12; new.cursos_permitidos := null;
    when 'juegos', 'taller' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      if new.voluntariado_modo = 'adultos_y_ninos' then new.voluntariado_modo := 'adultos'; end if;
    when 'barbacoa' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      new.voluntariado_modo := 'adultos_y_ninos'; new.voluntariado_habilitado := true;
      new.permite_invitados := false;
      if new.abierto_no_socios then new.publico_solo_actividades := true; end if;
      -- Sin cursos marcados = todos los alumnos del colegio
      if new.elegibilidad_modo = 'curso' and (new.cursos_permitidos is null or jsonb_array_length(new.cursos_permitidos) = 0) then
        new.cursos_permitidos := (select jsonb_agg(jsonb_build_object('etapa', e, 'curso', c)) from (values
          ('Infantil','0 años'),('Infantil','1 año'),('Infantil','2 años'),('Infantil','3 años'),('Infantil','4 años'),('Infantil','5 años'),
          ('Primaria','1º'),('Primaria','2º'),('Primaria','3º'),('Primaria','4º'),('Primaria','5º'),('Primaria','6º'),
          ('ESO','1º'),('ESO','2º'),('ESO','3º'),('ESO','4º'),('Bachillerato','1º'),('Bachillerato','2º')) v(e, c));
      end if;
    when 'comedor' then
      new.tipo_elegibilidad := 'adultos'; new.metodo_asignacion := 'sorteo';
      new.usa_prioridad_historial := true; new.requiere_pareja_adulto_alumno := false;
    when 'concurso' then
      new.usa_concurso_texto := true; new.sin_inscripcion := false;
    when 'informativo' then
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
    else null;
  end case;
  return new;
end;
$$;

create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
  v_nac date;
  v_edad integer;
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    if new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- La familia tiene que haber revisado sus datos (etapa, curso y aula)
  if not es_admin and new.tipo_miembro in ('adulto', 'alumno') and new.socio_id is not null
     and (select datos_revisados_en from socios where id = new.socio_id) is null then
    raise exception 'Antes de apuntaros a eventos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  -- Eventos por edad (p. ej. la Cabalgata): edad el día del evento
  if new.tipo_miembro = 'alumno' and not new.es_voluntario and new.actividad_id is null and ev.elegibilidad_modo = 'edad' then
    select fecha_nacimiento into v_nac from alumnos where id = new.alumno_id;
    if v_nac is null then
      raise exception 'Falta la fecha de nacimiento de este alumno o alumna: añadidla en Mis datos.';
    end if;
    v_edad := date_part('year', age(coalesce(ev.fecha::date, current_date), v_nac));
    if (ev.edad_min is not null and v_edad < ev.edad_min) or (ev.edad_max is not null and v_edad > ev.edad_max) then
      raise exception 'Este evento es para alumnos de % a % años.', coalesce(ev.edad_min, 0), coalesce(ev.edad_max, 99);
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario;
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto' and not i.es_voluntario
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;

-- Cabalgatas ya creadas: pasan a ser por edad (6 a 12 años)
update eventos set plantilla = plantilla where plantilla in ('cabalgata', 'barbacoa');

-- Reseteo anual: también vuelve a pedir la revisión de datos
-- (solo si ya está instalado el cron de supabase/cron-reseteo-anual.sql)
do $$ begin
  if exists (select 1 from pg_proc where proname = 'reseteo_anual_socios') then
    execute $f$create or replace function reseteo_anual_socios()
returns integer language plpgsql security definer set search_path = public as $body$
declare
  n integer;
begin
  -- cada curso nuevo, las familias vuelven a revisar etapa, curso y aula
  update socios set datos_revisados_en = null where datos_revisados_en is not null;
  with desactivados as (
    update socios s set estado = 'falta_pago'
    where s.estado = 'activa'
      and not exists (select 1 from adultos a where a.socio_id = s.id and a.role = 'admin')
    returning s.id
  ), alumnos_reset as (
    update alumnos al set verificado = false
    where al.socio_id in (select id from desactivados)
    returning 1
  )
  select count(*) into n from desactivados;
  return n;
end;
$body$;
$f$;
  end if;
end $$;

-- ==================================================================
-- DONACIONES DE MATERIAL. Cualquiera (socio o no) puede anunciar desde
-- donar.html lo que va a dejar en la caja de donaciones. Solo se recoge:
--   · libros del catálogo del Banco de Libros
--   · prendas del Banco de Uniformes (cualquier talla)
--   · instrumentos: carillones y flautas
--   · ropa de extraescolares: kimonos, chándal y pantalón de fútbol
--   · «otra cosa»: la Junta la revisa y puede rechazarla
-- Se guarda por la función de Netlify `donacion` (clave de servicio): solo
-- la Junta puede leer y cambiar la tabla.
-- Se puede ejecutar varias veces (también si ya se ejecutó la versión anterior).
-- ==================================================================
create table if not exists donaciones (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  items jsonb not null default '[]'::jsonb,
  otros text,
  nombre text not null,
  email text not null,
  telefono text,
  socio_id uuid references socios(id) on delete set null,
  estado text not null default 'pendiente',
  nota_junta text
);
-- Por si existía la primera versión de la tabla
alter table donaciones add column if not exists items jsonb not null default '[]'::jsonb;
alter table donaciones add column if not exists otros text;
do $$ begin
  if exists (select 1 from information_schema.columns where table_name = 'donaciones' and column_name = 'tipo') then
    alter table donaciones drop column tipo;
  end if;
  if exists (select 1 from information_schema.columns where table_name = 'donaciones' and column_name = 'descripcion') then
    update donaciones set otros = coalesce(otros, descripcion);
    alter table donaciones drop column descripcion;
  end if;
end $$;
alter table donaciones drop constraint if exists donaciones_estado_check;
update donaciones set estado = 'rechazada' where estado = 'descartada';
alter table donaciones add constraint donaciones_estado_check check (estado in ('pendiente','aceptada','recibida','rechazada'));
alter table donaciones drop constraint if exists donaciones_algo_check;
alter table donaciones add constraint donaciones_algo_check check (jsonb_array_length(items) > 0 or coalesce(otros, '') <> '');
create index if not exists donaciones_estado_idx on donaciones (estado, created_at desc);

alter table donaciones enable row level security;
drop policy if exists "junta ve las donaciones" on donaciones;
create policy "junta ve las donaciones" on donaciones for select using (is_admin());
drop policy if exists "junta gestiona las donaciones" on donaciones;
create policy "junta gestiona las donaciones" on donaciones for update using (is_admin()) with check (is_admin());
drop policy if exists "junta borra donaciones" on donaciones;
create policy "junta borra donaciones" on donaciones for delete using (is_admin());

-- ==================================================================
-- STOCK DONADO. Lo que llega en la caja de donaciones no entra directo
-- en los bancos: primero queda como «donado» hasta que la Junta lo revisa
-- (la ropa puede estar rota, un libro muy estropeado...). Desde ahí, con
-- un clic, pasa al stock real del Banco de Uniformes o del Banco de Libros
-- (los libros, con el código que se les pega), o se descarta.
-- Requiere migracion-donaciones.sql. Se puede ejecutar varias veces.
-- ==================================================================
alter table donaciones add column if not exists recibida_en timestamptz;

create table if not exists donado_stock (
  id uuid primary key default gen_random_uuid(),
  clave text not null unique,            -- libros:<id> · uniformes:<tipo>:<talla> · instrumentos:<art> · extraescolares:<art>:<talla>
  categoria text not null check (categoria in ('libros','uniformes','instrumentos','extraescolares')),
  libro_id uuid references libros_catalogo(id) on delete cascade,
  articulo text,                          -- título del libro, tipo de prenda o artículo
  detalle text,                           -- curso del libro o talla
  cantidad integer not null default 0 check (cantidad >= 0),
  updated_at timestamptz not null default now()
);
alter table donado_stock enable row level security;
drop policy if exists "junta ve el stock donado" on donado_stock;
create policy "junta ve el stock donado" on donado_stock for select using (is_admin());

create table if not exists donado_movimientos (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  clave text not null,
  texto text not null,
  cantidad integer not null,
  accion text not null check (accion in ('entra','al_banco','descartado')),
  nota text,
  donacion_id uuid references donaciones(id) on delete set null,
  creado_por_nombre text
);
alter table donado_movimientos enable row level security;
drop policy if exists "junta ve los movimientos del donado" on donado_movimientos;
create policy "junta ve los movimientos del donado" on donado_movimientos for select using (is_admin());

create or replace function _donado_texto(d donado_stock) returns text language sql immutable as $$
  select case d.categoria
    when 'libros' then 'Libro: ' || d.articulo || coalesce(' (' || d.detalle || ')', '')
    when 'uniformes' then 'Uniforme: ' || d.articulo || ', talla ' || d.detalle
    when 'instrumentos' then 'Instrumento: ' || d.articulo
    else 'Extraescolares: ' || d.articulo || coalesce(', talla ' || d.detalle, '') end
$$;

-- La Junta confirma lo que ha llegado en la caja de una donación (puede
-- corregir las cantidades: lo que de verdad había). Entra en el stock donado.
create or replace function donaciones_recibir(p_donacion uuid, p_items jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_don donaciones; v_it jsonb; v_cant integer; v_clave text; v_fila donado_stock; v_nombre text;
  v_libro libros_catalogo;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select * into v_don from donaciones where id = p_donacion for update;
  if not found then raise exception 'No existe esa donación.'; end if;
  if v_don.recibida_en is not null then raise exception 'Esta donación ya se recibió.'; end if;
  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  for v_it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    v_cant := coalesce((v_it->>'cantidad')::integer, 0);
    continue when v_cant <= 0;
    if v_it->>'categoria' = 'libros' then
      select * into v_libro from libros_catalogo where id = (v_it->>'libro_id')::uuid;
      if not found then raise exception 'Un libro de la donación ya no está en el catálogo.'; end if;
      v_clave := 'libros:' || v_libro.id;
      insert into donado_stock (clave, categoria, libro_id, articulo, detalle, cantidad)
      values (v_clave, 'libros', v_libro.id, v_libro.titulo, v_libro.curso || ' de ' || v_libro.etapa, 0) on conflict (clave) do nothing;
    elsif v_it->>'categoria' = 'uniformes' then
      v_clave := 'uniformes:' || (v_it->>'tipo') || ':' || (v_it->>'talla');
      insert into donado_stock (clave, categoria, articulo, detalle, cantidad)
      values (v_clave, 'uniformes', v_it->>'tipo', v_it->>'talla', 0) on conflict (clave) do nothing;
    elsif v_it->>'categoria' in ('instrumentos', 'extraescolares') then
      v_clave := (v_it->>'categoria') || ':' || (v_it->>'articulo') || coalesce(':' || nullif(trim(v_it->>'talla'), ''), '');
      insert into donado_stock (clave, categoria, articulo, detalle, cantidad)
      values (v_clave, v_it->>'categoria', v_it->>'articulo', nullif(trim(v_it->>'talla'), ''), 0) on conflict (clave) do nothing;
    else
      continue;
    end if;
    update donado_stock set cantidad = cantidad + v_cant, updated_at = now() where clave = v_clave returning * into v_fila;
    insert into donado_movimientos (clave, texto, cantidad, accion, donacion_id, creado_por_nombre)
    values (v_clave, _donado_texto(v_fila), v_cant, 'entra', p_donacion, v_nombre);
  end loop;
  update donaciones set estado = 'recibida', recibida_en = now() where id = p_donacion;
end;
$$;
grant execute on function donaciones_recibir(uuid, jsonb) to authenticated;

-- Pasar al banco: uniformes al stock del Banco de Uniformes; libros como
-- ejemplares nuevos del Banco de Libros con sus códigos (uno por libro).
create or replace function donado_al_banco(p_id uuid, p_cantidad integer, p_codigos text[] default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_fila donado_stock; v_nombre text; v_cod text;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select * into v_fila from donado_stock where id = p_id for update;
  if not found then raise exception 'No existe en el stock donado.'; end if;
  if p_cantidad is null or p_cantidad <= 0 then raise exception 'La cantidad tiene que ser mayor que 0.'; end if;
  if p_cantidad > v_fila.cantidad then raise exception 'Solo hay % en el stock donado.', v_fila.cantidad; end if;
  if v_fila.categoria = 'uniformes' then
    perform uniformes_mover_stock(v_fila.articulo, v_fila.detalle, p_cantidad, 'sumar', 'Donación');
  elsif v_fila.categoria = 'libros' then
    if coalesce(array_length(p_codigos, 1), 0) <> p_cantidad then
      raise exception 'Escribe un código por cada libro (% códigos).', p_cantidad;
    end if;
    foreach v_cod in array p_codigos loop
      if exists (select 1 from libros_ejemplares where codigo = trim(v_cod)) then
        raise exception 'El código % ya existe en el Banco de Libros.', trim(v_cod);
      end if;
      insert into libros_ejemplares (libro_id, codigo) values (v_fila.libro_id, trim(v_cod));
    end loop;
  else
    raise exception 'Esto no tiene banco: se queda en el stock donado.';
  end if;
  update donado_stock set cantidad = cantidad - p_cantidad, updated_at = now() where id = p_id;
  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  insert into donado_movimientos (clave, texto, cantidad, accion, nota, creado_por_nombre)
  values (v_fila.clave, _donado_texto(v_fila), p_cantidad, 'al_banco',
          case when v_fila.categoria = 'libros' then 'Códigos: ' || array_to_string(p_codigos, ', ') end, v_nombre);
end;
$$;
grant execute on function donado_al_banco(uuid, integer, text[]) to authenticated;

-- Descartar (roto, muy estropeado...)
create or replace function donado_descartar(p_id uuid, p_cantidad integer, p_motivo text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_fila donado_stock; v_nombre text;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select * into v_fila from donado_stock where id = p_id for update;
  if not found then raise exception 'No existe en el stock donado.'; end if;
  if p_cantidad is null or p_cantidad <= 0 then raise exception 'La cantidad tiene que ser mayor que 0.'; end if;
  if p_cantidad > v_fila.cantidad then raise exception 'Solo hay % en el stock donado.', v_fila.cantidad; end if;
  update donado_stock set cantidad = cantidad - p_cantidad, updated_at = now() where id = p_id;
  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  insert into donado_movimientos (clave, texto, cantidad, accion, nota, creado_por_nombre)
  values (v_fila.clave, _donado_texto(v_fila), p_cantidad, 'descartado', nullif(trim(coalesce(p_motivo, '')), ''), v_nombre);
end;
$$;
grant execute on function donado_descartar(uuid, integer, text) to authenticated;

-- ==================================================================
-- VENTA DE LOTERÍA y LUGAR de los eventos.
-- · Columna «lugar» para todos los eventos (dónde es).
-- · Tipo de evento «loteria»: se publica día, hora y lugar; nadie se
--   apunta y lo ve todo el mundo (también sin cuenta, en la web pública).
--   Varias fechas de venta se crean de una vez como eventos separados.
-- Requiere migracion-eventos-v2.sql y migracion-datos-familia.sql.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table eventos add column if not exists lugar text;

alter table eventos drop constraint if exists eventos_plantilla_check;
alter table eventos add constraint eventos_plantilla_check check (plantilla is null or plantilla in
  ('chocolatada', 'cabalgata', 'juegos', 'taller', 'barbacoa', 'comedor', 'concurso', 'informativo', 'loteria'));

create or replace function eventos_aplicar_tipo()
returns trigger language plpgsql as $$
begin
  if new.plantilla is null then return new; end if;
  -- Por defecto, con inscripción normal
  if new.plantilla not in ('concurso', 'informativo', 'loteria') then
    new.sin_inscripcion := false; new.usa_concurso_texto := false;
  end if;
  if new.plantilla in ('juegos', 'taller', 'barbacoa', 'concurso') then
    new.tipo_elegibilidad := 'alumnos';
    if new.elegibilidad_modo is null then new.elegibilidad_modo := 'curso'; end if;
  end if;
  case new.plantilla
    when 'chocolatada' then
      new.tipo_elegibilidad := 'toda_familia'; new.pide_alergias := true; new.alumnos_requieren_adulto := true;
      new.permite_invitados := true; new.abierto_no_socios := false; new.publico_solo_actividades := false;
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
    when 'cabalgata' then
      new.tipo_elegibilidad := 'toda_familia'; new.metodo_asignacion := 'sorteo';
      new.requiere_pareja_adulto_alumno := true; new.usa_prioridad_historial := false;
      -- Solo alumnos de 6 a 12 años (edad el día de la cabalgata), no por curso
      new.elegibilidad_modo := 'edad'; new.edad_min := 6; new.edad_max := 12; new.cursos_permitidos := null;
    when 'juegos', 'taller' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      if new.voluntariado_modo = 'adultos_y_ninos' then new.voluntariado_modo := 'adultos'; end if;
    when 'barbacoa' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      new.voluntariado_modo := 'adultos_y_ninos'; new.voluntariado_habilitado := true;
      new.permite_invitados := false;
      if new.abierto_no_socios then new.publico_solo_actividades := true; end if;
      -- Sin cursos marcados = todos los alumnos del colegio
      if new.elegibilidad_modo = 'curso' and (new.cursos_permitidos is null or jsonb_array_length(new.cursos_permitidos) = 0) then
        new.cursos_permitidos := (select jsonb_agg(jsonb_build_object('etapa', e, 'curso', c)) from (values
          ('Infantil','0 años'),('Infantil','1 año'),('Infantil','2 años'),('Infantil','3 años'),('Infantil','4 años'),('Infantil','5 años'),
          ('Primaria','1º'),('Primaria','2º'),('Primaria','3º'),('Primaria','4º'),('Primaria','5º'),('Primaria','6º'),
          ('ESO','1º'),('ESO','2º'),('ESO','3º'),('ESO','4º'),('Bachillerato','1º'),('Bachillerato','2º')) v(e, c));
      end if;
    when 'comedor' then
      new.tipo_elegibilidad := 'adultos'; new.metodo_asignacion := 'sorteo';
      new.usa_prioridad_historial := true; new.requiere_pareja_adulto_alumno := false;
    when 'concurso' then
      new.usa_concurso_texto := true; new.sin_inscripcion := false;
    when 'informativo' then
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
    when 'loteria' then
      -- Venta de Lotería: día, hora y lugar. Nadie se apunta y la ve todo el mundo
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
      new.abierto_no_socios := true; new.publico_solo_actividades := false;
      new.voluntariado_modo := 'no'; new.voluntariado_habilitado := false; new.permite_invitados := false;
    else null;
  end case;
  return new;
end;
$$;

-- ==================================================================
-- REVISIÓN DE SEGURIDAD (octubre 2026). Cierra huecos por los que una
-- familia, desde la consola del navegador, podía saltarse las reglas:
--  1. Cambiar su inscripción a un evento (marcarse «ganador» de un sorteo,
--     pasar de voluntario a apuntado, cambiar de evento o de alumno).
--  2. Apuntar a eventos a adultos o alumnos de OTRA familia.
--  3. Colarse en la Mochila Jugona Exploradora ya «asignada».
--  4. Pasar el turno de la Mochila sin que a la siguiente familia le llegue
--     el email (ahora la revisión de cada 15 minutos manda los que falten).
--  5. Marcar «datos de la familia revisados» sin completar etapa, curso y aula.
-- Requiere las migraciones de eventos, mochila v2 y datos de familia.
-- Se puede ejecutar varias veces.
-- ==================================================================

-- 1. Inscripciones: la familia solo puede cambiar el acompañante
create or replace function eventos_proteger_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.estado is distinct from old.estado
     or new.es_voluntario is distinct from old.es_voluntario
     or new.evento_id is distinct from old.evento_id
     or new.actividad_id is distinct from old.actividad_id
     or new.tipo_miembro is distinct from old.tipo_miembro
     or new.socio_id is distinct from old.socio_id
     or new.adulto_id is distinct from old.adulto_id
     or new.alumno_id is distinct from old.alumno_id
     or new.grupo_id is distinct from old.grupo_id then
    raise exception 'Esta inscripción no se puede cambiar. Quítala y vuelve a apuntarte.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_proteger_inscripcion on evento_inscripciones;
create trigger trg_eventos_proteger_inscripcion before update on evento_inscripciones
for each row execute function eventos_proteger_inscripcion();

-- 2. Inscripciones: solo adultos y alumnos de la propia familia
create or replace function eventos_inscripcion_de_la_familia()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.adulto_id is not null and not exists (select 1 from adultos where id = new.adulto_id and socio_id = new.socio_id) then
    raise exception 'Solo puedes apuntar a adultos de tu familia.';
  end if;
  if new.alumno_id is not null and not exists (select 1 from alumnos where id = new.alumno_id and socio_id = new.socio_id) then
    raise exception 'Solo puedes apuntar a alumnos de tu familia.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_inscripcion_de_la_familia on evento_inscripciones;
create trigger trg_evento_inscripcion_de_la_familia before insert on evento_inscripciones
for each row execute function eventos_inscripcion_de_la_familia();

-- 3. Mochila: quien se apunta entra siempre esperando, al final
create or replace function mochila_asignar_posicion()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  lock table mochila_cola in share row exclusive mode;
  new.posicion := coalesce((select max(posicion) from mochila_cola), 0) + 1;
  if auth.uid() is not null and not is_admin() then
    new.estado := 'espera'; new.notificado_en := null;
    new.fecha_entrega := null; new.fecha_devolucion_prevista := null;
  end if;
  return new;
end;
$$;

-- 4. Mochila: se anota cuándo se mandó el email del turno
alter table mochila_cola add column if not exists aviso_enviado_en timestamptz;
-- Las familias que ya tienen el turno ya recibieron su email
update mochila_cola set aviso_enviado_en = notificado_en where estado = 'asignada' and aviso_enviado_en is null;

-- 5. «Datos revisados» solo lo pone confirmar_datos_familia() (o la Junta)
create or replace function confirmar_datos_familia()
returns void language plpgsql security definer set search_path = public as $$
declare v_socio uuid := mi_socio_id(); v_faltan text;
begin
  if v_socio is null then raise exception 'No se pudo identificar tu cuenta de socio.'; end if;
  select string_agg(nombre, ', ' order by nombre) into v_faltan from alumnos
  where socio_id = v_socio and (coalesce(btrim(etapa), '') = '' or coalesce(btrim(curso), '') = '' or coalesce(btrim(aula), '') = '');
  if v_faltan is not null then
    raise exception 'Falta la etapa, el curso o el aula de: %.', v_faltan;
  end if;
  perform set_config('ampa.confirmando_datos', 'si', true);
  update socios set datos_revisados_en = now() where id = v_socio;
  perform set_config('ampa.confirmando_datos', '', true);
end;
$$;
grant execute on function confirmar_datos_familia() to authenticated;

create or replace function proteger_campos_socio()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.estado is distinct from old.estado and new.estado <> 'baja' then
    raise exception 'Solo el AMPA puede cambiar el estado de la cuenta.';
  end if;
  if new.numero_secuencial is distinct from old.numero_secuencial
     or new.anio_ultima_cuota is distinct from old.anio_ultima_cuota
     or new.codigo_asociacion is distinct from old.codigo_asociacion
     or new.motivo_rechazo is distinct from old.motivo_rechazo
     or new.reactivacion_solicitada_en is distinct from old.reactivacion_solicitada_en then
    raise exception 'Solo el AMPA puede cambiar el número de socio o la cuota.';
  end if;
  if new.datos_revisados_en is distinct from old.datos_revisados_en
     and coalesce(current_setting('ampa.confirmando_datos', true), '') <> 'si' then
    raise exception 'Para confirmar los datos de la familia usa el botón de Mis datos.';
  end if;
  return new;
end;
$$;

-- =====================================================================
-- Banco de Libros: prestar un ejemplar a mano a un alumno/a
-- (sin convocatoria). Se puede ejecutar más de una vez.
-- =====================================================================

alter table prestamo_items add column if not exists a_mano boolean not null default false;

-- Un préstamo a mano no tiene convocatoria
do $$
declare r record;
begin
  for r in select conname from pg_constraint
           where conrelid = 'prestamo_items'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) like '%convocatoria_id IS NOT NULL%'
  loop
    execute format('alter table prestamo_items drop constraint %I', r.conname);
  end loop;
end $$;
alter table prestamo_items add constraint prestamo_items_convocatoria_o_a_mano
  check (tipo = 'donacion' or convocatoria_id is not null or a_mano);

-- Las familias no pueden crear préstamos a mano
create or replace function prestamo_items_proteger_a_mano()
returns trigger language plpgsql as $$
begin
  if new.a_mano and not is_admin() then
    raise exception 'Solo la Junta puede prestar libros a mano.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_prestamo_items_proteger_a_mano on prestamo_items;
create trigger trg_prestamo_items_proteger_a_mano before insert or update on prestamo_items
  for each row execute function prestamo_items_proteger_a_mano();

-- Prestar: el ejemplar pasa a «prestado» y queda entregado hoy al alumno/a
create or replace function prestamo_admin_prestar(p_ejemplar_id uuid, p_alumno_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_ej libros_ejemplares;
  v_al alumnos;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_ej from libros_ejemplares where id = p_ejemplar_id for update;
  if not found then raise exception 'El ejemplar no existe.'; end if;
  if v_ej.estado <> 'disponible' then raise exception 'Ese ejemplar no está disponible.'; end if;
  select * into v_al from alumnos where id = p_alumno_id;
  if not found then raise exception 'El alumno/a no existe.'; end if;

  insert into prestamo_items (alumno_id, socio_id, libro_id, tipo, a_mano, ejemplar_id, estado, fecha_asignacion, entregado_en)
  values (v_al.id, v_al.socio_id, v_ej.libro_id, 'solicitud', true, v_ej.id, 'asignado', current_date, current_date);
  update libros_ejemplares set estado = 'prestado' where id = v_ej.id;
end;
$$;
grant execute on function prestamo_admin_prestar(uuid, uuid) to authenticated;

-- ==================================================================
-- MOCHILA JUGONA EXPLORADORA: ASIGNAR, ENTREGAR, RECIBIR y CARTA DE COMPROMISO
--
-- Cómo funciona ahora:
--   · «Asignar»  (Junta): la siguiente familia de la lista recibe el turno y
--                 un email con las fechas de entrega y devolución (la Junta
--                 las puede cambiar al asignar). Se puede asignar aunque otra familia tenga la
--                 mochila en casa (es para la semana siguiente).
--   · «La queremos» (familia, 24 h): queda «aceptada». La recogerá el viernes
--                 (de 17:30 a 18:00) y la devolverá el viernes siguiente
--                 (de 16:00 a 16:30).
--   · «Recibir»  (Junta): la familia que la tenía la devuelve. Sale de la
--                 lista y todas suben un puesto.
--   · «Entregar» (Junta): se da en mano a la familia con el turno. Solo se
--                 puede si la mochila está en el AMPA (ya recibida).
--   · Carta de compromiso: cada familia puede firmarla en la web cuando
--     quiera (o a mano al recogerla). No depende de tener turno.
-- Se puede ejecutar varias veces.
-- ==================================================================

-- 1. Nuevo estado «aceptada» ------------------------------------------------
alter table mochila_cola drop constraint if exists mochila_cola_estado_check;
alter table mochila_cola add constraint mochila_cola_estado_check
  check (estado in ('espera', 'asignada', 'aceptada', 'la_tiene'));

-- Puede haber a la vez una familia con la mochila en casa y otra con el turno
drop index if exists mochila_cola_un_turno;
create unique index if not exists mochila_cola_una_en_casa on mochila_cola ((true)) where estado = 'la_tiene';
create unique index if not exists mochila_cola_un_turno_siguiente on mochila_cola ((true)) where estado in ('asignada', 'aceptada');

-- 2. Viernes de recogida y devolución -------------------------------------
-- Siguiente viernes (estrictamente después de p_desde)
create or replace function mochila_viernes_tras(p_desde date)
returns date language sql immutable as $$
  select p_desde + (case when (5 - extract(isodow from p_desde)::int + 7) % 7 = 0 then 7
                         else (5 - extract(isodow from p_desde)::int + 7) % 7 end);
$$;

-- Viernes en que recogerá la mochila la familia con turno: el día en que la
-- devuelve quien la tiene (si aún no ha pasado) o, si está en el AMPA, el
-- siguiente viernes.
create or replace function mochila_viernes_recogida()
returns date language sql stable security definer set search_path = public as $$
  select coalesce(
    (select fecha_devolucion_prevista from mochila_cola
      where estado = 'la_tiene' and fecha_devolucion_prevista >= current_date),
    mochila_viernes_tras(current_date));
$$;
revoke all on function mochila_viernes_recogida() from public, anon;

-- La siguiente familia que espera (la de puesto más bajo)
create or replace function mochila_siguiente_en_espera()
returns uuid language sql stable security definer set search_path = public as $$
  select id from mochila_cola where estado = 'espera' order by posicion limit 1;
$$;
revoke all on function mochila_siguiente_en_espera() from public, anon, authenticated;

-- 3. Junta: «Asignar» -------------------------------------------------------
drop function if exists mochila_admin_entregar();
drop function if exists mochila_admin_asignar();
-- p_entrega / p_devolucion: las fechas que pone la Junta (si no, los viernes
-- que tocan: recogida y una semana después)
create or replace function mochila_admin_asignar(p_entrega date default null, p_devolucion date default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_e date; v_d date;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  if exists (select 1 from mochila_cola where estado in ('asignada', 'aceptada')) then
    raise exception 'Ya hay una familia con el turno de la semana siguiente.';
  end if;
  v_id := mochila_siguiente_en_espera();
  if v_id is null then raise exception 'No hay ninguna familia esperando en la lista.'; end if;
  v_e := coalesce(p_entrega, mochila_viernes_recogida());
  v_d := coalesce(p_devolucion, v_e + 7);
  if v_d <= v_e then raise exception 'La fecha de devolución tiene que ser posterior a la de entrega.'; end if;
  update mochila_cola set estado = 'asignada', notificado_en = now(),
    fecha_entrega = v_e, fecha_devolucion_prevista = v_d
  where id = v_id;
  return v_id;
end;
$$;
grant execute on function mochila_admin_asignar(date, date) to authenticated;

-- 4. Familia: «La queremos» -> aceptada, con sus viernes -------------------
create or replace function mochila_confirmar()
returns void language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_viernes date;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found or e.estado <> 'asignada' then
    raise exception 'Ahora mismo no tenéis turno para la mochila.';
  end if;
  -- Las fechas las puso la Junta al asignar (si faltan, los viernes que tocan)
  v_viernes := coalesce(e.fecha_entrega, mochila_viernes_recogida());
  update mochila_cola set estado = 'aceptada', fecha_entrega = v_viernes,
    fecha_devolucion_prevista = coalesce(e.fecha_devolucion_prevista, v_viernes + 7)
  where id = e.id;
end;
$$;
grant execute on function mochila_confirmar() to authenticated;

-- 5. Junta: «Entregar» (en mano). Solo si la mochila ya está en el AMPA ----
create or replace function mochila_admin_entregada()
returns void language plpgsql security definer set search_path = public as $$
declare e mochila_cola;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  if exists (select 1 from mochila_cola where estado = 'la_tiene') then
    raise exception 'La mochila no ha vuelto todavía: márcala antes como recibida.';
  end if;
  select * into e from mochila_cola where estado in ('asignada', 'aceptada');
  if not found then raise exception 'Ninguna familia tiene el turno: asígnala antes.'; end if;
  update mochila_cola set estado = 'la_tiene', fecha_entrega = current_date,
    fecha_devolucion_prevista = case when e.fecha_devolucion_prevista > current_date then e.fecha_devolucion_prevista
                                     else mochila_viernes_tras(current_date) end
  where id = e.id;
end;
$$;
grant execute on function mochila_admin_entregada() to authenticated;

-- 6. Turno que se libera: pasa a la siguiente que espera --------------------
create or replace function mochila_esperar_semana()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; s mochila_cola;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found or e.estado <> 'asignada' then
    raise exception 'Ahora mismo no tenéis turno para la mochila.';
  end if;
  select * into s from mochila_cola where estado = 'espera' and posicion > e.posicion order by posicion limit 1;
  if not found then
    raise exception 'No hay más familias en la lista: no se puede pasar el turno.';
  end if;
  set constraints mochila_cola_posicion_unica deferred;
  update mochila_cola set posicion = s.posicion, estado = 'espera', notificado_en = null,
    fecha_entrega = null, fecha_devolucion_prevista = null where id = e.id;
  update mochila_cola set posicion = e.posicion, estado = 'asignada', notificado_en = now(),
    fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = s.id;
  return s.id;
end;
$$;
grant execute on function mochila_esperar_semana() to authenticated;

create or replace function mochila_desapuntarse()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then raise exception 'No estáis en la lista de la mochila.'; end if;
  if e.estado = 'la_tiene' then
    raise exception 'Tenéis la mochila en casa: devolvedla a la Junta antes de desapuntaros.';
  end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  if e.estado in ('asignada', 'aceptada') then
    v_sig := mochila_siguiente_en_espera();
    if v_sig is not null then
      update mochila_cola set estado = 'asignada', notificado_en = now(),
        fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = v_sig;
    end if;
  end if;
  return v_sig;
end;
$$;
grant execute on function mochila_desapuntarse() to authenticated;

create or replace function mochila_caducar_turno()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'asignada' and notificado_en < now() - interval '24 hours';
  if not found then return null; end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  v_sig := mochila_siguiente_en_espera();
  if v_sig is not null then
    update mochila_cola set estado = 'asignada', notificado_en = now(),
      fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = v_sig;
  end if;
  return v_sig;
end;
$$;
revoke all on function mochila_caducar_turno() from public, anon, authenticated;

-- 7. Junta: «Editar lista». Quien la tiene, siempre primera. Mientras una
--    familia tiene el turno (le ha llegado el email), la lista no se toca:
--    se libera cuando lo rechaza, caduca o se le entrega la mochila.
create or replace function mochila_admin_guardar_lista(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
declare v_tiene uuid;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  if exists (select 1 from mochila_cola where estado in ('asignada', 'aceptada')) then
    raise exception 'Hay una familia con el turno asignado: la lista no se puede cambiar hasta que lo rechace o se le entregue la mochila.';
  end if;
  p_ids := coalesce(p_ids, '{}');
  select id into v_tiene from mochila_cola where estado = 'la_tiene';
  if v_tiene is not null and (array_length(p_ids, 1) is null or p_ids[1] <> v_tiene) then
    raise exception 'La familia que tiene la mochila no se puede mover ni quitar: márcala antes como recibida.';
  end if;
  if exists (select 1 from unnest(p_ids) x where not exists (select 1 from mochila_cola c where c.id = x)) then
    raise exception 'La lista ha cambiado mientras la editabas. Recarga la página.';
  end if;
  delete from mochila_cola where not (id = any(p_ids));
  set constraints mochila_cola_posicion_unica deferred;
  update mochila_cola c set posicion = o.n
  from unnest(p_ids) with ordinality as o(id, n) where c.id = o.id;
end;
$$;
grant execute on function mochila_admin_guardar_lista(uuid[]) to authenticated;

-- 8. Lo que ve la familia (añade si ha firmado la carta) --------------------
create table if not exists mochila_compromisos (
  socio_id uuid primary key references socios(id) on delete cascade,
  archivo_url text not null,
  firmado_por uuid references adultos(id) on delete set null,
  firmado_en timestamptz not null default now()
);
alter table mochila_compromisos enable row level security;
-- Solo puede firmar la carta la familia que ha aceptado el turno
create or replace function mochila_puedo_firmar_carta()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from mochila_cola where socio_id = mi_socio_id() and estado = 'aceptada');
$$;
grant execute on function mochila_puedo_firmar_carta() to authenticated;
grant select, insert, update on mochila_compromisos to authenticated;
drop policy if exists "familia ve su carta de la mochila" on mochila_compromisos;
create policy "familia ve su carta de la mochila" on mochila_compromisos for select
  using (socio_id = mi_socio_id() or is_admin());
drop policy if exists "familia firma su carta de la mochila" on mochila_compromisos;
create policy "familia firma su carta de la mochila" on mochila_compromisos for insert
  with check (socio_id = mi_socio_id() and firmado_por = auth.uid() and mochila_puedo_firmar_carta());
drop policy if exists "familia vuelve a firmar su carta de la mochila" on mochila_compromisos;
create policy "familia vuelve a firmar su carta de la mochila" on mochila_compromisos for update
  using (socio_id = mi_socio_id()) with check (socio_id = mi_socio_id() and firmado_por = auth.uid() and mochila_puedo_firmar_carta());
drop policy if exists "junta gestiona las cartas de la mochila" on mochila_compromisos;
create policy "junta gestiona las cartas de la mochila" on mochila_compromisos for all
  using (is_admin()) with check (is_admin());

insert into storage.buckets (id, name, public) values ('mochila-compromisos', 'mochila-compromisos', false)
on conflict (id) do nothing;
drop policy if exists "familia sube su carta de la mochila" on storage.objects;
create policy "familia sube su carta de la mochila" on storage.objects for insert
  with check (bucket_id = 'mochila-compromisos' and (storage.foldername(name))[1] = mi_socio_id()::text and mochila_puedo_firmar_carta());
drop policy if exists "familia ve su carta de la mochila en storage" on storage.objects;
create policy "familia ve su carta de la mochila en storage" on storage.objects for select
  using (bucket_id = 'mochila-compromisos' and ((storage.foldername(name))[1] = mi_socio_id()::text or is_admin()));

create or replace function mochila_mi_estado()
returns jsonb language plpgsql security definer set search_path = public stable as $$
declare
  e mochila_cola;
  v_esperan integer;
  v_prestada boolean;
  v_carta timestamptz;
begin
  select count(*) filter (where estado <> 'la_tiene'), bool_or(estado = 'la_tiene')
    into v_esperan, v_prestada from mochila_cola;
  select firmado_en into v_carta from mochila_compromisos where socio_id = mi_socio_id();
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then
    return jsonb_build_object('apuntada', false, 'esperan', v_esperan, 'prestada', coalesce(v_prestada, false), 'carta_firmada_en', v_carta);
  end if;
  return jsonb_build_object(
    'apuntada', true,
    'estado', e.estado,
    'puesto', e.posicion - case when coalesce(v_prestada, false) and e.estado <> 'la_tiene' then 1 else 0 end,
    'esperan', v_esperan,
    'prestada', coalesce(v_prestada, false),
    'hay_detras', exists (select 1 from mochila_cola where estado = 'espera' and posicion > e.posicion),
    'notificado_en', e.notificado_en,
    'fecha_entrega', e.fecha_entrega,
    'fecha_devolucion_prevista', e.fecha_devolucion_prevista,
    -- con turno pero sin aceptar: qué viernes la recogería
    'viernes_recogida', case when e.estado = 'asignada' then coalesce(e.fecha_entrega, mochila_viernes_recogida()) end,
    'carta_firmada_en', v_carta
  );
end;
$$;
grant execute on function mochila_mi_estado() to authenticated;

-- ==================================================================
-- REVISIÓN DEL 12 DE OCTUBRE
--  1. Eventos: ir al evento y ser voluntario/a son excluyentes para cada persona.
--     Un alumno/a, vaya al evento o sea voluntario/a, necesita un adulto de su
--     familia en el evento (yendo o como voluntario/a, da igual cuál).
--     No se puede quitar al último adulto mientras queden alumnos/as que dependen de él.
--  2. Justificantes de pago: cada familia ve los suyos (antes no los veía y
--     la web decía «Falta el justificante» aunque estuviera subido).
-- Se puede ejecutar varias veces.
-- ==================================================================

-- 1. Ir al evento y ser voluntario/a son excluyentes para una misma persona.
--    Un alumno/a puede ir al evento acompañado de un adulto de su familia que
--    vaya al evento o que sea voluntario/a (no hace falta que sea lo mismo).
create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
  v_nac date;
  v_edad integer;
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    if new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- La familia tiene que haber revisado sus datos (etapa, curso y aula)
  if not es_admin and new.tipo_miembro in ('adulto', 'alumno') and new.socio_id is not null
     and (select datos_revisados_en from socios where id = new.socio_id) is null then
    raise exception 'Antes de apuntaros a eventos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  -- Eventos por edad (p. ej. la Cabalgata): edad el día del evento
  if new.tipo_miembro = 'alumno' and not new.es_voluntario and new.actividad_id is null and ev.elegibilidad_modo = 'edad' then
    select fecha_nacimiento into v_nac from alumnos where id = new.alumno_id;
    if v_nac is null then
      raise exception 'Falta la fecha de nacimiento de este alumno o alumna: añadidla en Mis datos.';
    end if;
    v_edad := date_part('year', age(coalesce(ev.fecha::date, current_date), v_nac));
    if (ev.edad_min is not null and v_edad < ev.edad_min) or (ev.edad_max is not null and v_edad > ev.edad_max) then
      raise exception 'Este evento es para alumnos de % a % años.', coalesce(ev.edad_min, 0), coalesce(ev.edad_max, 99);
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario;
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto'   -- vale si el adulto va al evento o es voluntario/a
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;

-- 1b. Alumno/a voluntario/a: basta con un adulto de la familia en el evento,
--     vaya al evento o sea voluntario/a
create or replace function verificar_alumno_voluntario_acompanado()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.tipo_miembro = 'alumno' and new.es_voluntario = true and new.actividad_id is null then
    if not exists (
      select 1 from evento_inscripciones
      where evento_id = new.evento_id and socio_id = new.socio_id and actividad_id is null
        and tipo_miembro = 'adulto'
    ) then
      raise exception 'Un alumno o alumna solo puede ser voluntario/a si un adulto de la familia está en el evento (yendo o como voluntario/a).';
    end if;
  end if;
  return new;
end;
$$;

-- 1c. No dejar a alumnos/as sin adulto: no se puede quitar al último adulto de
--     la familia en el evento si quedan alumnos/as que dependen de él
create or replace function eventos_no_dejar_alumnos_solos()
returns trigger language plpgsql security definer set search_path = public as $$
declare ev eventos%rowtype;
begin
  if old.tipo_miembro <> 'adulto' or old.actividad_id is not null then return old; end if;
  if auth.uid() is null or is_admin() then return old; end if;
  -- Borrados en cascada (se borra el adulto, la familia o el evento): no se comprueba
  if not exists (select 1 from adultos where id = old.adulto_id) then return old; end if;
  select * into ev from eventos where id = old.evento_id;
  if not found then return old; end if;
  if exists (
    select 1 from evento_inscripciones i
    where i.evento_id = old.evento_id and i.socio_id = old.socio_id and i.actividad_id is null
      and i.tipo_miembro = 'adulto' and i.id <> old.id
  ) then return old; end if;
  if exists (
    select 1 from evento_inscripciones i
    where i.evento_id = old.evento_id and i.socio_id = old.socio_id and i.actividad_id is null
      and i.tipo_miembro = 'alumno'
      and (i.es_voluntario or (ev.alumnos_requieren_adulto and i.responsable_adulto_id is null))
  ) then
    raise exception 'No se puede quitar: es el único adulto de la familia en el evento y hay alumnos/as que van con él. Quita antes a los alumnos/as.';
  end if;
  return old;
end;
$$;
drop trigger if exists trg_eventos_no_dejar_alumnos_solos on evento_inscripciones;
create trigger trg_eventos_no_dejar_alumnos_solos before delete on evento_inscripciones
  for each row execute function eventos_no_dejar_alumnos_solos();

-- 2. La familia ve sus propios justificantes
drop policy if exists "familia ve sus comprobantes" on comprobantes_pago;
create policy "familia ve sus comprobantes" on comprobantes_pago for select
  using (
    socio_id = mi_socio_id()
    or exists (select 1 from evento_inscripciones i where i.id = evento_inscripcion_id and i.socio_id = mi_socio_id())
  );

-- 3. Cada familia ve sus donaciones (para consultarlas después de enviarlas)
drop policy if exists "familia ve sus donaciones" on donaciones;
create policy "familia ve sus donaciones" on donaciones for select
  using (socio_id is not null and socio_id = mi_socio_id());

-- 4. Personas no socias: se apuntan varias a la vez con una sola transferencia.
--    Cada persona tiene su fila de justificante, todas con el mismo pago_id,
--    el mismo archivo y el importe total.
alter table comprobantes_pago add column if not exists pago_id uuid;
alter table comprobantes_pago add column if not exists importe numeric(8,2);
create index if not exists comprobantes_pago_pago_idx on comprobantes_pago (pago_id);

-- ==================================================================
-- EVENTOS A LA MISMA HORA (incompatibles). La Junta marca, al crear o
-- editar un evento, con qué otros eventos coincide. Un alumno o alumna
-- apuntado/a a uno no puede apuntarse a otro de ellos (si no salió en
-- un sorteo, sí puede). Cada pareja se guarda una vez (a < b).
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists evento_incompatibles (
  evento_a uuid not null references eventos(id) on delete cascade,
  evento_b uuid not null references eventos(id) on delete cascade,
  primary key (evento_a, evento_b),
  check (evento_a < evento_b)
);
alter table evento_incompatibles enable row level security;
drop policy if exists "todos ven las incompatibilidades" on evento_incompatibles;
create policy "todos ven las incompatibilidades" on evento_incompatibles for select using (true);
drop policy if exists "admins gestionan las incompatibilidades" on evento_incompatibles;
create policy "admins gestionan las incompatibilidades" on evento_incompatibles for all
  using (is_admin()) with check (is_admin());

-- Junta: guarda la lista de eventos a la misma hora que p_evento. Todos los
-- del grupo quedan incompatibles entre sí (quitar uno de la lista solo lo
-- separa de p_evento).
-- Devuelve cuántos alumnos/as ya estaban apuntados a la vez a este evento
-- y a alguno de esos (para avisar).
create or replace function evento_guardar_incompatibles(p_evento uuid, p_otros uuid[])
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  p_otros := coalesce(p_otros, '{}');
  delete from evento_incompatibles where (evento_a = p_evento or evento_b = p_evento);
  -- Son a la misma hora entre todos: cada pareja del grupo queda marcada
  insert into evento_incompatibles (evento_a, evento_b)
  select x, y from unnest(array_append(p_otros, p_evento)) x, unnest(array_append(p_otros, p_evento)) y
  where x < y and exists (select 1 from eventos e where e.id = x) and exists (select 1 from eventos e where e.id = y)
  on conflict do nothing;
  select count(distinct i.alumno_id) into n
  from evento_inscripciones i join evento_inscripciones j
    on j.alumno_id = i.alumno_id and j.evento_id = any(p_otros) and j.evento_id <> p_evento
  where i.evento_id = p_evento and i.alumno_id is not null
    and i.estado <> 'no_ganador' and j.estado <> 'no_ganador';
  return n;
end;
$$;
grant execute on function evento_guardar_incompatibles(uuid, uuid[]) to authenticated;

-- Al apuntar a un alumno/a: no puede estar ya en un evento a la misma hora
create or replace function eventos_validar_incompatibles()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_titulo text; v_nombre text;
begin
  if new.alumno_id is null or new.estado = 'no_ganador' then return new; end if;
  select e.titulo into v_titulo
  from evento_incompatibles x
  join eventos e on e.id = case when x.evento_a = new.evento_id then x.evento_b else x.evento_a end
  where (x.evento_a = new.evento_id or x.evento_b = new.evento_id)
    and exists (select 1 from evento_inscripciones i
                where i.evento_id = e.id and i.alumno_id = new.alumno_id
                  and i.estado <> 'no_ganador' and i.id is distinct from new.id)
  limit 1;
  if v_titulo is not null then
    select nombre into v_nombre from alumnos where id = new.alumno_id;
    raise exception '% ya está apuntado/a a «%», que es a la misma hora.', coalesce(v_nombre, 'Este alumno/a'), v_titulo;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_validar_incompatibles on evento_inscripciones;
create trigger trg_eventos_validar_incompatibles before insert or update of alumno_id, evento_id on evento_inscripciones
  for each row execute function eventos_validar_incompatibles();

-- ==================================================================
-- CURSO DE WARHAMMER 40,000 (12 sesiones). Tipo de evento «warhammer»:
--  · Los alumnos socios se apuntan una vez y quedan en las 12 sesiones,
--    aunque se apunten después de la primera. Gratis para socios.
--  · No socios: pagan el curso completo (48 € por defecto).
--  · Las fechas de las sesiones se publican poco a poco (evento_sesiones).
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table eventos drop constraint if exists eventos_plantilla_check;
alter table eventos add constraint eventos_plantilla_check check (plantilla is null or plantilla in
  ('chocolatada', 'cabalgata', 'juegos', 'taller', 'barbacoa', 'comedor', 'concurso', 'informativo', 'loteria', 'warhammer'));

create or replace function eventos_aplicar_tipo()
returns trigger language plpgsql as $$
begin
  if new.plantilla is null then return new; end if;
  -- Por defecto, con inscripción normal
  if new.plantilla not in ('concurso', 'informativo', 'loteria') then
    new.sin_inscripcion := false; new.usa_concurso_texto := false;
  end if;
  if new.plantilla in ('juegos', 'taller', 'barbacoa', 'concurso', 'warhammer') then
    new.tipo_elegibilidad := 'alumnos';
    if new.elegibilidad_modo is null then new.elegibilidad_modo := 'curso'; end if;
  end if;
  case new.plantilla
    when 'chocolatada' then
      new.tipo_elegibilidad := 'toda_familia'; new.pide_alergias := true; new.alumnos_requieren_adulto := true;
      new.permite_invitados := true; new.abierto_no_socios := false; new.publico_solo_actividades := false;
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
    when 'cabalgata' then
      new.tipo_elegibilidad := 'toda_familia'; new.metodo_asignacion := 'sorteo';
      new.requiere_pareja_adulto_alumno := true; new.usa_prioridad_historial := false;
      -- Solo alumnos de 6 a 12 años (edad el día de la cabalgata), no por curso
      new.elegibilidad_modo := 'edad'; new.edad_min := 6; new.edad_max := 12; new.cursos_permitidos := null;
    when 'juegos', 'taller' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      if new.voluntariado_modo = 'adultos_y_ninos' then new.voluntariado_modo := 'adultos'; end if;
    when 'barbacoa' then
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      new.voluntariado_modo := 'adultos_y_ninos'; new.voluntariado_habilitado := true;
      new.permite_invitados := false;
      if new.abierto_no_socios then new.publico_solo_actividades := true; end if;
      -- Sin cursos marcados = todos los alumnos del colegio
      if new.elegibilidad_modo = 'curso' and (new.cursos_permitidos is null or jsonb_array_length(new.cursos_permitidos) = 0) then
        new.cursos_permitidos := (select jsonb_agg(jsonb_build_object('etapa', e, 'curso', c)) from (values
          ('Infantil','0 años'),('Infantil','1 año'),('Infantil','2 años'),('Infantil','3 años'),('Infantil','4 años'),('Infantil','5 años'),
          ('Primaria','1º'),('Primaria','2º'),('Primaria','3º'),('Primaria','4º'),('Primaria','5º'),('Primaria','6º'),
          ('ESO','1º'),('ESO','2º'),('ESO','3º'),('ESO','4º'),('Bachillerato','1º'),('Bachillerato','2º')) v(e, c));
      end if;
    when 'warhammer' then
      -- Curso de 12 sesiones: los alumnos socios se apuntan al curso entero
      -- (gratis) en cualquier momento; los no socios pagan el curso completo
      new.metodo_asignacion := 'aforo'; new.requiere_pareja_adulto_alumno := false;
      new.permite_invitados := false; new.abierto_no_socios := true; new.publico_solo_actividades := false;
      new.voluntariado_modo := 'no'; new.voluntariado_habilitado := false;
      new.precio_invitado := coalesce(new.precio_invitado, 48);
    when 'comedor' then
      new.tipo_elegibilidad := 'adultos'; new.metodo_asignacion := 'sorteo';
      new.usa_prioridad_historial := true; new.requiere_pareja_adulto_alumno := false;
    when 'concurso' then
      new.usa_concurso_texto := true; new.sin_inscripcion := false;
    when 'informativo' then
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
    when 'loteria' then
      -- Venta de Lotería: día, hora y lugar. Nadie se apunta y la ve todo el mundo
      new.sin_inscripcion := true; new.usa_concurso_texto := false;
      new.abierto_no_socios := true; new.publico_solo_actividades := false;
      new.voluntariado_modo := 'no'; new.voluntariado_habilitado := false; new.permite_invitados := false;
    else null;
  end case;
  return new;
end;
$$;

create table if not exists evento_sesiones (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  numero integer not null,
  titulo text not null,
  contenido text,
  fecha timestamptz,          -- vacía hasta que la Junta la publica
  created_at timestamptz not null default now(),
  unique (evento_id, numero)
);
alter table evento_sesiones enable row level security;
drop policy if exists "todos ven las sesiones" on evento_sesiones;
create policy "todos ven las sesiones" on evento_sesiones for select using (true);
drop policy if exists "admins gestionan las sesiones" on evento_sesiones;
create policy "admins gestionan las sesiones" on evento_sesiones for all using (is_admin()) with check (is_admin());

-- Al crear un curso de Warhammer se crean sus 12 sesiones (sin fecha)
create or replace function eventos_crear_sesiones_warhammer()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.plantilla = 'warhammer' and not exists (select 1 from evento_sesiones where evento_id = new.id) then
    insert into evento_sesiones (evento_id, numero, titulo, contenido)
    select new.id, v.n, v.t, v.c from (values
    (1,'Bienvenida, Montaje y Perfiles de Atributos','Pintura / Montaje (Teoría): Introducción al universo de Warhammer 40,000, tipos de plástico/resina y herramientas básicas (alicates de corte, cuchilla de modelismo, lima, pegamento de plástico y cianoacrilato).
Pintura / Montaje (Práctica): Retirada segura de piezas de las matrices, eliminación de líneas de molde y montaje de las miniaturas con las que se trabajará durante el curso.
Reglas Básicas (30 min): Introducción a las hojas de datos y explicación detallada de los atributos clave.'),
    (2,'Imprimación, Peanas y Tiradas de Dados','Pintura / Montaje (Teoría): Función de la imprimación en aerosol, selección de tonos base y factores ambientales para un pulverizado correcto. Introducción a la textura en peanas.
Pintura / Montaje (Práctica): Preparación de peanas y aplicación de aerosol de imprimación a las miniaturas.
Reglas Básicas (30 min): Mecánica básica de tiradas de D6: chequeos de atributos, concepto de ''impactar a X+'', ''herir a X+'' (tabla de Fuerza vs Resistencia) y tiradas de salvación.'),
    (3,'Técnica BSL (Base) y la Fase de Movimiento','Pintura / Montaje (Teoría): Uso de la paleta húmeda, dilución adecuada de la pintura acrílica y definición del esquema de color.
Pintura / Montaje (Práctica): Aplicación de la capa base sobre todo el modelo, sin tapar detalles.
Reglas Básicas (30 min): Fase de Movimiento: distancia de movimiento, avanzar, cohesión de unidad y tipos de terreno básico.'),
    (4,'Técnica BSL (Sombras y Luces) y Fase de Disparo','Pintura / Montaje (Teoría): Teoría de la luz cenital, sombras con tintas y luces con pincel seco y perfilado.
Pintura / Montaje (Práctica): Aplicación de sombras y luces sobre la capa base para completar la técnica BSL.
Reglas Básicas (30 min): Fase de Disparo: alcance de armas, tipos de armas, línea de Visión y cobertura.'),
    (5,'Escenografía Casera y Fases de Carga y Combate','Pintura / Montaje (Teoría): Uso de materiales caseros cotidianos y económicos. Diseño de estructuras y edificios.
Pintura / Montaje (Práctica): Creación de ruinas y elementos de cobertura.
Reglas Básicas (30 min): Fase de Carga y Combate: declarar cargas, distancia de carga, intervención heroica, orden de combate, ataques y consolidación.'),
    (6,'Pintado de Escenografía y Fase de Mando / Moral','Pintura / Montaje (Teoría): Técnicas de pintura rápida para escenografía (pincel seco masivo y lavados de gran volumen).
Pintura / Montaje (Práctica): Pintado de las ruinas construidas en la sesión anterior y acabado de las peanas de las miniaturas.
Reglas Básicas (30 min): Fase de Mando y Chequeos de Moral / Acobardamiento: impacto de las bajas en el control de objetivos.'),
    (7,'Speedpainting (Slapchop) y Objetivos / Misiones','Pintura / Montaje (Teoría): Concepto de contraste rápido, pre-sombreado en escala de grises y uso de pinturas Contrast / Speedpaint / Xpress Color.
Pintura / Montaje (Práctica): Pintado completo de una unidad utilizando la técnica Slapchop de principio a fin en una sola sesión.
Reglas Básicas (30 min): Marcadores de objetivo, puntuación de Objetivos Primarios y tipos de misiones.'),
    (8,'Veladuras / Transiciones Suaves y Estratagemas','Pintura / Montaje (Teoría): Consistencia Glaze (veladura), control de la carga del pincel y dirección de la pincelada para degradados suaves sin aerógrafo.
Pintura / Montaje (Práctica): Degradados en capas, telas o armaduras destacadas de un personaje o héroe del ejército.
Reglas Básicas (30 min): Puntos de Mando (CP), uso de Estratagemas básicas (Repetición de tirada, etc.).'),
    (9,'Simulación Completa de Turno (Partida de Prueba)','Pintura / Montaje: Retoques finales de pintura y preparación de las fuerzas para la liga. Protección de miniaturas (barniz mate/satinado en aerosol) y aplicación de calcomanías.
Teoría / Estrategia: Cómo construir una lista de ejército equilibrada a puntos reducidos.
Reglas (Práctica Integrada - 1h 30min): Partida de simulación a pequeña escala (1-2 unidades por lado) aplicando la secuencia completa del turno (Mando, Movimiento, Disparo, Carga, Combate) y resolución de dudas antes del comienzo de la liga.'),
    (10,'Creación de Listas a Puntos Reducidos y Jornada 1 de Liga','Liga - Ronda 1: Primeros emparejamientos entre los participantes con supervisión directa del instructor para resolver dudas de reglas.'),
    (11,'Jornada 2 de Liga – Objetivos Secundarios','Liga - Ronda 2: Partidas de la liga incorporando Objetivos Secundarios para aumentar la profundidad táctica del juego.'),
    (12,'Jornada 3 de Liga – Integración de Escenografía Casera','Liga - Ronda 3: Partidas utilizando la escenografía creada por los propios alumnos, aplicando reglas de cobertura pesada, terrenos impasables y ruinas.')

    ) v(n, t, c);
  end if;
  return null;
end;
$$;
drop trigger if exists trg_eventos_crear_sesiones on eventos;
create trigger trg_eventos_crear_sesiones after insert or update of plantilla on eventos
  for each row execute function eventos_crear_sesiones_warhammer();

-- ==================================================================
-- TALLERES: QUIÉN RECOGE AL ALUMNO/A E INSTRUCCIONES ESPECIALES
--  · En los talleres (juegos de mesa, talleres y Curso de Warhammer), al
--    apuntar a un alumno/a socio hay que decir si lo recoge una persona
--    diferente (Sí/No, obligatorio). Si es que sí: nombre, apellidos y móvil,
--    y esa persona sale como adulto responsable en los listados. Los no
--    socios no: ya escriben a mano el adulto responsable.
--  · En el Curso de Warhammer la familia puede marcar que sale solo/a; en
--    ese caso no hace falta decir quién lo recoge.
--  · Al crear un evento se puede activar «Instrucciones especiales»: una
--    nota opcional al apuntar a un alumno/a (sale antes, llega tarde...).
-- Las inscripciones anteriores no se tocan.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table eventos add column if not exists pide_instrucciones boolean not null default false;

alter table evento_inscripciones add column if not exists instrucciones text;
alter table evento_inscripciones add column if not exists sale_solo boolean;
alter table evento_inscripciones add column if not exists recoge_otra boolean;
alter table evento_inscripciones add column if not exists recoge_nombre text;
alter table evento_inscripciones add column if not exists recoge_apellidos text;
alter table evento_inscripciones add column if not exists recoge_movil text;

create or replace function eventos_validar_recogida()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  v_movil text;
begin
  -- Solo para el alumno/a que va al evento (no subactividades ni voluntarios)
  if new.actividad_id is not null or new.es_voluntario
     or not (new.tipo_miembro = 'alumno' or (new.tipo_miembro = 'publico' and new.alumno_nombre is not null)) then
    new.instrucciones := null; new.sale_solo := null; new.recoge_otra := null;
    new.recoge_nombre := null; new.recoge_apellidos := null; new.recoge_movil := null;
    return new;
  end if;

  select * into ev from eventos where id = new.evento_id;
  if not found then return new; end if;

  new.instrucciones := case when ev.pide_instrucciones then nullif(btrim(new.instrucciones), '') end;

  if ev.plantilla is null or ev.plantilla not in ('juegos', 'taller', 'warhammer') then
    new.sale_solo := null; new.recoge_otra := null;
    new.recoge_nombre := null; new.recoge_apellidos := null; new.recoge_movil := null;
    return new;
  end if;

  if ev.plantilla = 'warhammer' then
    new.sale_solo := coalesce(new.sale_solo, false);
  else
    new.sale_solo := null;
  end if;
  -- Los no socios ya escriben a mano el adulto responsable: no se les pregunta
  if coalesce(new.sale_solo, false) or new.tipo_miembro = 'publico' then
    new.recoge_otra := null; new.recoge_nombre := null; new.recoge_apellidos := null; new.recoge_movil := null;
    return new;
  end if;

  if new.recoge_otra is null then
    raise exception 'Indica si recoge al alumno/a una persona diferente.';
  end if;
  if new.recoge_otra then
    new.recoge_nombre := nullif(btrim(new.recoge_nombre), '');
    new.recoge_apellidos := nullif(btrim(new.recoge_apellidos), '');
    new.recoge_movil := nullif(btrim(new.recoge_movil), '');
    if new.recoge_nombre is null or new.recoge_apellidos is null or new.recoge_movil is null then
      raise exception 'Escribe el nombre, los apellidos y el móvil de la persona que recoge al alumno/a.';
    end if;
    v_movil := regexp_replace(regexp_replace(new.recoge_movil, '[\s.()-]', '', 'g'), '^(\+34|0034)', '');
    if v_movil !~ '^[0-9]{9}$' then
      raise exception 'El móvil de la persona que recoge al alumno/a no es válido (9 cifras).';
    end if;
  else
    new.recoge_nombre := null; new.recoge_apellidos := null; new.recoge_movil := null;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_eventos_validar_recogida on evento_inscripciones;
create trigger trg_eventos_validar_recogida
before insert or update of instrucciones, sale_solo, recoge_otra, recoge_nombre, recoge_apellidos, recoge_movil
on evento_inscripciones
for each row execute function eventos_validar_recogida();

-- Inscripción pública (no socios): guarda también las instrucciones y si sale solo/a
create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
begin
  select publico_solo_actividades into v_solo from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, tiene_alergias, alergias, respuesta_extra,
      instrucciones, sale_solo)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra',
      p_datos->>'instrucciones', (p_datos->>'sale_solo')::boolean)
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, respuesta_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra')
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;
grant execute on function evento_inscribir_publico(uuid, jsonb, uuid[]) to anon, authenticated;

-- ==================================================================
-- DOMICILIACIÓN ⇔ IBAN
--  · Una cuenta con domiciliación bancaria tiene IBAN, y una cuenta con
--    IBAN tiene domiciliación bancaria. La base de datos ya no deja guardar
--    una cosa sin la otra.
--  · La familia que elige domiciliación en el alta queda «pendiente de
--    firmar» (sepa_pendiente) hasta que firma la orden SEPA: la web se la
--    pide al entrar. También puede pasar a pagar por transferencia.
--  · Las familias ya no pueden cambiar la forma de pago ni el IBAN a mano:
--    solo firmando la orden SEPA (o la Junta desde el panel).
--  · Arregla los datos que ya hay:
--      - con IBAN y sin domiciliación → domiciliación;
--      - con domiciliación y sin IBAN → pendiente de firmar la orden.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table socios add column if not exists sepa_pendiente boolean not null default false;

-- 1. Normaliza el IBAN (sin espacios, en mayúsculas) y aplica la regla
create or replace function socios_normalizar_pago()
returns trigger language plpgsql set search_path = public as $$
begin
  new.iban := nullif(upper(regexp_replace(coalesce(new.iban, ''), '[\s-]', '', 'g')), '');
  if new.forma_pago = 'Domiciliación Bancaria' and new.iban is null then
    raise exception 'Con domiciliación bancaria hace falta el IBAN.';
  end if;
  if new.iban is not null and new.forma_pago is distinct from 'Domiciliación Bancaria' then
    raise exception 'Con IBAN, la forma de pago es domiciliación bancaria (o borra el IBAN).';
  end if;
  -- Ya hay forma de pago: no queda nada pendiente de firmar
  if new.forma_pago is not null then new.sepa_pendiente := false; end if;
  return new;
end;
$$;

-- 2. Arregla los datos actuales (antes del trigger y de la restricción)
drop trigger if exists trg_socios_normalizar_pago on socios;
alter table socios drop constraint if exists socios_domiciliacion_iban;
update socios set iban = nullif(upper(regexp_replace(coalesce(iban, ''), '[\s-]', '', 'g')), '')
  where iban is distinct from nullif(upper(regexp_replace(coalesce(iban, ''), '[\s-]', '', 'g')), '');
update socios set forma_pago = 'Domiciliación Bancaria', sepa_pendiente = false
  where iban is not null and forma_pago is distinct from 'Domiciliación Bancaria';
update socios set forma_pago = null, sepa_pendiente = true
  where forma_pago = 'Domiciliación Bancaria' and iban is null;

create trigger trg_socios_normalizar_pago before insert or update on socios
  for each row execute function socios_normalizar_pago();
alter table socios add constraint socios_domiciliacion_iban
  check ((coalesce(forma_pago, '') = 'Domiciliación Bancaria') = (iban is not null));

-- 3. La familia no cambia la forma de pago ni el IBAN a mano
create or replace function proteger_campos_socio()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or is_admin() then return new; end if;
  if new.estado is distinct from old.estado and new.estado <> 'baja' then
    raise exception 'Solo el AMPA puede cambiar el estado de la cuenta.';
  end if;
  if new.numero_secuencial is distinct from old.numero_secuencial
     or new.anio_ultima_cuota is distinct from old.anio_ultima_cuota
     or new.codigo_asociacion is distinct from old.codigo_asociacion
     or new.motivo_rechazo is distinct from old.motivo_rechazo
     or new.reactivacion_solicitada_en is distinct from old.reactivacion_solicitada_en then
    raise exception 'Solo el AMPA puede cambiar el número de socio o la cuota.';
  end if;
  if new.datos_revisados_en is distinct from old.datos_revisados_en
     and coalesce(current_setting('ampa.confirmando_datos', true), '') <> 'si' then
    raise exception 'Para confirmar los datos de la familia usa el botón de Mis datos.';
  end if;
  if (new.forma_pago is distinct from old.forma_pago or new.iban is distinct from old.iban
      or new.sepa_pendiente is distinct from old.sepa_pendiente)
     and coalesce(current_setting('ampa.cambiando_pago', true), '') <> 'si' then
    raise exception 'Para domiciliar la cuota firma la orden SEPA en Mis datos.';
  end if;
  return new;
end;
$$;

-- 4. Firmar la orden SEPA: domicilia la cuota con ese IBAN
create or replace function mandato_sepa_firmar(
  p_iban text, p_archivo_url text, p_datos_finales jsonb, p_aviso_diferencias boolean
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid := mi_socio_id();
  v_iban text := upper(regexp_replace(coalesce(p_iban, ''), '[\s-]', '', 'g'));
  v_id uuid;
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;
  if v_iban !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$' then
    raise exception 'Falta el IBAN o no es válido.';
  end if;

  update mandatos_sepa set vigente = false where socio_id = v_socio_id and vigente = true;

  insert into mandatos_sepa (socio_id, adulto_id, iban, archivo_final_url, datos_finales, aviso_diferencias, vigente)
  values (v_socio_id, auth.uid(), v_iban, p_archivo_url, p_datos_finales, p_aviso_diferencias, true)
  returning id into v_id;

  perform set_config('ampa.cambiando_pago', 'si', true);
  update socios set forma_pago = 'Domiciliación Bancaria', iban = v_iban, sepa_pendiente = false where id = v_socio_id;
  perform set_config('ampa.cambiando_pago', '', true);

  return v_id;
end;
$$;
grant execute on function mandato_sepa_firmar(text, text, jsonb, boolean) to authenticated;

-- 5. Eligió domiciliación pero prefiere pagar por transferencia
create or replace function socio_pagar_por_transferencia()
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid := mi_socio_id();
begin
  if v_socio_id is null then
    raise exception 'No se pudo identificar tu cuenta de socio.';
  end if;
  if not exists (select 1 from socios where id = v_socio_id and sepa_pendiente) then
    raise exception 'Para dejar la domiciliación, escribe a la Junta del AMPA.';
  end if;
  perform set_config('ampa.cambiando_pago', 'si', true);
  update socios set forma_pago = 'Transferencia', iban = null, sepa_pendiente = false where id = v_socio_id;
  perform set_config('ampa.cambiando_pago', '', true);
end;
$$;
grant execute on function socio_pagar_por_transferencia() to authenticated;

-- ==================================================================
-- DOCUMENTOS FIRMADOS DE EVENTOS: PRIVADOS
--  · Los documentos que firman las familias en los eventos (autorizaciones
--    y similares) solo los ven esa familia y la Junta. Antes cualquiera que
--    supiera la ruta podía leerlos.
--  · Las plantillas en blanco de cada evento las pueden leer todos (las
--    familias las necesitan para rellenarlas).
--  · La web abre los archivos con enlaces temporales; los documentos que ya
--    estaban guardados siguen abriéndose igual.
-- Se puede ejecutar varias veces.
-- ==================================================================
update storage.buckets set public = false where id = 'documentos-evento';

-- Leer: la plantilla de un evento (carpeta = id del evento), los documentos
-- de tu familia (carpeta = tu nº de cuenta) o todo si eres de la Junta
drop policy if exists "todos leen documentos de evento visibles" on storage.objects;
drop policy if exists "leer documentos de evento: plantillas, los tuyos y la Junta" on storage.objects;
create policy "leer documentos de evento: plantillas, los tuyos y la Junta" on storage.objects for select
  using (bucket_id = 'documentos-evento' and (
    is_admin()
    or (storage.foldername(name))[1] = mi_socio_id()::text
    or exists (select 1 from eventos e where e.id::text = (storage.foldername(name))[1])
  ));

-- Subir: la familia solo en su carpeta; la Junta las plantillas
drop policy if exists "usuarios suben documentos de evento" on storage.objects;
drop policy if exists "subir documentos de evento: familia en su carpeta y la Junta" on storage.objects;
create policy "subir documentos de evento: familia en su carpeta y la Junta" on storage.objects for insert
  with check (bucket_id = 'documentos-evento' and (
    is_admin() or (storage.foldername(name))[1] = mi_socio_id()::text
  ));

-- ==================================================================
-- CURSO DE WARHAMMER: TALLERES Y EVENTOS QUE COINCIDEN CON UNA SESIÓN
--  · La Junta marca, en cada taller o evento, con qué sesiones del curso
--    coincide (evento_sesion_incompatibles).
--  · Un alumno/a del curso no puede apuntarse a un taller o evento que
--    coincide con una de sus sesiones.
--  · Un alumno/a apuntado a un taller o evento que coincide con una sesión
--    no puede apuntarse al curso mientras ese taller no haya pasado. Cuando
--    ya ha pasado, sí puede (y entonces queda limitado para los siguientes).
--  · Un alumno/a puede salir del curso cuando quiera, pero ya no puede volver
--    a apuntarse (curso_bajas). La Junta sí puede volver a apuntarlo.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists evento_sesion_incompatibles (
  evento_id uuid not null references eventos(id) on delete cascade,
  sesion_id uuid not null references evento_sesiones(id) on delete cascade,
  primary key (evento_id, sesion_id)
);
alter table evento_sesion_incompatibles enable row level security;
drop policy if exists "todos ven las coincidencias con sesiones" on evento_sesion_incompatibles;
create policy "todos ven las coincidencias con sesiones" on evento_sesion_incompatibles for select using (true);
drop policy if exists "admins gestionan las coincidencias con sesiones" on evento_sesion_incompatibles;
create policy "admins gestionan las coincidencias con sesiones" on evento_sesion_incompatibles for all
  using (is_admin()) with check (is_admin());

create table if not exists curso_bajas (
  evento_id uuid not null references eventos(id) on delete cascade,
  alumno_id uuid not null references alumnos(id) on delete cascade,
  socio_id uuid references socios(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (evento_id, alumno_id)
);
alter table curso_bajas enable row level security;
drop policy if exists "familia ve sus bajas de cursos" on curso_bajas;
create policy "familia ve sus bajas de cursos" on curso_bajas for select
  using (socio_id = mi_socio_id() or is_admin());
drop policy if exists "admins gestionan las bajas de cursos" on curso_bajas;
create policy "admins gestionan las bajas de cursos" on curso_bajas for all
  using (is_admin()) with check (is_admin());

-- Junta: guarda las sesiones con las que coincide p_evento. Devuelve cuántos
-- alumnos/as ya estaban a la vez en el taller y en el curso (para avisar).
create or replace function evento_guardar_sesiones_incompatibles(p_evento uuid, p_sesiones uuid[])
returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  delete from evento_sesion_incompatibles where evento_id = p_evento;
  insert into evento_sesion_incompatibles (evento_id, sesion_id)
  select p_evento, s.id from evento_sesiones s
  where s.id = any(coalesce(p_sesiones, '{}')) and s.evento_id <> p_evento
  on conflict do nothing;
  select count(distinct i.alumno_id) into n
  from evento_sesion_incompatibles x
  join evento_sesiones s on s.id = x.sesion_id
  join evento_inscripciones i on i.evento_id = p_evento and i.alumno_id is not null and i.estado <> 'no_ganador'
  join evento_inscripciones c on c.evento_id = s.evento_id and c.alumno_id = i.alumno_id and c.actividad_id is null and c.estado <> 'no_ganador'
  where x.evento_id = p_evento;
  return n;
end;
$$;
grant execute on function evento_guardar_sesiones_incompatibles(uuid, uuid[]) to authenticated;

-- Al apuntar a un alumno/a: comprueba las coincidencias con las sesiones
create or replace function eventos_validar_sesiones()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_plantilla text; v_titulo text; v_curso text; v_num integer; v_nombre text;
begin
  if new.alumno_id is null or new.actividad_id is not null or new.estado = 'no_ganador' then return new; end if;
  select plantilla, titulo into v_plantilla, v_curso from eventos where id = new.evento_id;
  select nombre into v_nombre from alumnos where id = new.alumno_id;
  v_nombre := coalesce(v_nombre, 'Este alumno/a');

  if v_plantilla = 'warhammer' then
    -- Salió del curso: no puede volver (la Junta sí puede apuntarlo)
    if not coalesce(is_admin(), false)
       and exists (select 1 from curso_bajas b where b.evento_id = new.evento_id and b.alumno_id = new.alumno_id) then
      raise exception '% se desapuntó de «%» y ya no puede volver a apuntarse.', v_nombre, v_curso;
    end if;
    -- Apuntado/a a un taller que coincide con una sesión y que todavía no ha pasado
    select e.titulo, s.numero into v_titulo, v_num
    from evento_sesion_incompatibles x
    join evento_sesiones s on s.id = x.sesion_id
    join eventos e on e.id = x.evento_id
    where s.evento_id = new.evento_id
      and coalesce(e.fecha, s.fecha, now() + interval '1 day') > now()
      and exists (select 1 from evento_inscripciones i
                  where i.evento_id = x.evento_id and i.alumno_id = new.alumno_id and i.estado <> 'no_ganador')
    order by s.numero limit 1;
    if v_titulo is not null then
      raise exception '% está apuntado/a a «%», que coincide con la sesión % del curso. Cuando haya pasado podrá apuntarse.', v_nombre, v_titulo, v_num;
    end if;
  else
    -- Alumno/a del curso: no puede ir a algo que coincide con una de sus sesiones
    select c.titulo, s.numero into v_titulo, v_num
    from evento_sesion_incompatibles x
    join evento_sesiones s on s.id = x.sesion_id
    join eventos c on c.id = s.evento_id
    where x.evento_id = new.evento_id
      and exists (select 1 from evento_inscripciones i
                  where i.evento_id = c.id and i.alumno_id = new.alumno_id and i.actividad_id is null and i.estado <> 'no_ganador')
    order by s.numero limit 1;
    if v_titulo is not null then
      raise exception '% está apuntado/a a «%» y la sesión % es a la misma hora.', v_nombre, v_titulo, v_num;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_validar_sesiones on evento_inscripciones;
create trigger trg_eventos_validar_sesiones before insert on evento_inscripciones
  for each row execute function eventos_validar_sesiones();

-- Cuando la familia saca a un alumno/a del curso, queda apuntado que salió
create or replace function eventos_registrar_baja_curso()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.alumno_id is not null and old.actividad_id is null and not old.es_voluntario
     and auth.uid() is not null and not coalesce(is_admin(), false)
     and exists (select 1 from eventos e where e.id = old.evento_id and e.plantilla = 'warhammer') then
    insert into curso_bajas (evento_id, alumno_id, socio_id) values (old.evento_id, old.alumno_id, old.socio_id)
    on conflict do nothing;
  end if;
  return old;
end;
$$;
drop trigger if exists trg_eventos_registrar_baja_curso on evento_inscripciones;
create trigger trg_eventos_registrar_baja_curso after delete on evento_inscripciones
  for each row execute function eventos_registrar_baja_curso();

-- ==================================================================
-- AVISOS EN EL MÓVIL Y EL ORDENADOR (notificaciones push)
--  · Cada adulto puede activar los avisos en sus dispositivos (móvil,
--    ordenador). Se guarda la «suscripción» que da el navegador.
--  · La Junta, desde Eventos, avisa de una actividad nueva a las familias
--    que tienen algún alumno/a que puede apuntarse. Se guarda cuándo se
--    avisó y a cuántas familias.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists push_suscripciones (
  endpoint text primary key,
  p256dh text not null,
  auth text not null,
  adulto_id uuid not null references adultos(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  dispositivo text,
  created_at timestamptz not null default now()
);
alter table push_suscripciones enable row level security;
drop policy if exists "cada adulto ve sus dispositivos con avisos" on push_suscripciones;
create policy "cada adulto ve sus dispositivos con avisos" on push_suscripciones for select
  using (adulto_id = auth.uid() or is_admin());

-- Activar los avisos en este dispositivo (si el dispositivo era de otro
-- adulto, pasa a ser de quien lo activa ahora)
create or replace function push_guardar_suscripcion(p_endpoint text, p_p256dh text, p_auth text, p_dispositivo text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_socio uuid := mi_socio_id();
begin
  if auth.uid() is null or v_socio is null then raise exception 'Inicia sesión para activar los avisos.'; end if;
  if coalesce(p_endpoint, '') !~ '^https://' or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then
    raise exception 'El navegador no ha dado los datos de los avisos.';
  end if;
  insert into push_suscripciones (endpoint, p256dh, auth, adulto_id, socio_id, dispositivo)
  values (p_endpoint, p_p256dh, p_auth, auth.uid(), v_socio, left(p_dispositivo, 200))
  on conflict (endpoint) do update set p256dh = excluded.p256dh, auth = excluded.auth,
    adulto_id = excluded.adulto_id, socio_id = excluded.socio_id, dispositivo = excluded.dispositivo, created_at = now();
end;
$$;
grant execute on function push_guardar_suscripcion(text, text, text, text) to authenticated;

-- Desactivar los avisos en este dispositivo
create or replace function push_quitar_suscripcion(p_endpoint text)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from push_suscripciones where endpoint = p_endpoint and (adulto_id = auth.uid() or is_admin());
end;
$$;
grant execute on function push_quitar_suscripcion(text) to authenticated;

-- Último aviso de cada evento
alter table eventos add column if not exists aviso_push_en timestamptz;
alter table eventos add column if not exists aviso_push_familias integer;
-- ==================================================================
-- MIS DATOS: LA FAMILIA PUEDE BORRAR A UN ALUMNO/A
--  · Cuando quiera (por ejemplo, si deja el colegio). Se borran también sus
--    inscripciones y peticiones pendientes.
--  · No si tiene libros del Banco de Libros entregados y sin devolver: así no
--    se pierde la constancia de que los tiene (la Junta sí puede borrarlo,
--    p. ej. después de marcarlos como perdidos).
-- Se puede ejecutar varias veces.
-- ==================================================================
create or replace function alumnos_antes_de_borrar()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_n integer;
begin
  if auth.uid() is null or coalesce(is_admin(), false) then return old; end if;
  select count(*) into v_n from prestamo_items
  where alumno_id = old.id and entregado_en is not null and fecha_devolucion is null and not coalesce(perdido, false);
  if v_n > 0 then
    raise exception '% tiene % libro(s) del Banco de Libros sin devolver. Devolvedlos antes de borrarlo/a (o hablad con la Junta).', old.nombre, v_n;
  end if;
  return old;
end;
$$;
drop trigger if exists trg_alumnos_antes_de_borrar on alumnos;
create trigger trg_alumnos_antes_de_borrar before delete on alumnos
  for each row execute function alumnos_antes_de_borrar();
-- ==================================================================
-- LOTERÍA (panel de la Junta)
--  · Cada año, una campaña (por ejemplo «Lotería de Navidad 2026») con
--    sus talonarios. Cada talonario tiene 25 participaciones de 5 € (125 €
--    el talonario entero); las participaciones van numeradas seguidas:
--    talonario 1 → 1-25, talonario 2 → 26-50...
--  · De cada talonario se apunta quién lo tiene (una familia socia o
--    cualquier otra persona), cuántas participaciones ha vendido, si lo ha
--    devuelto y cada ingreso de su dinero en la cuenta del AMPA.
--  · No se puede ingresar más de lo vendido, ni vender más participaciones
--    de las que tiene el talonario.
--  · Todo cambio queda en el historial (quién lo hizo y cuándo).
--  · La campaña se comienza (fecha desde la que hay participaciones) y se
--    cierra cuando ya no se venden más. Mientras está abierta, en la página
--    principal y en el portal sale «Quiero comprar Lotería» (loteria.html):
--    las fechas de venta y un mensaje para la Junta (loteria_mensajes).
--  · Solo la Junta lo ve y lo toca.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists loteria_campanas (
  id uuid primary key default gen_random_uuid(),
  nombre text not null,
  numeros text,                                   -- número(s) que juega el AMPA
  precio numeric(6,2) not null default 5 check (precio > 0),
  donativo numeric(6,2) not null default 1 check (donativo >= 0),   -- de cada participación, lo que es donativo para el AMPA (no se juega)
  participaciones_por_talonario integer not null default 25 check (participaciones_por_talonario between 1 and 500),
  inicio date,                                    -- desde cuándo hay participaciones (campaña comenzada)
  cerrada_en timestamptz,                         -- ya no se venden más
  created_at timestamptz not null default now()
);

create table if not exists loteria_talonarios (
  id uuid primary key default gen_random_uuid(),
  campana_id uuid not null references loteria_campanas(id) on delete cascade,
  numero integer not null check (numero > 0),
  socio_id uuid references socios(id) on delete set null,
  titular_nombre text,
  titular_movil text,
  entregado_en date,
  vendidas integer not null default 0 check (vendidas >= 0),
  devuelto_en date,                               -- devuelve las que no ha vendido
  nota text,
  updated_at timestamptz not null default now(),
  unique (campana_id, numero)
);
create index if not exists loteria_talonarios_socio on loteria_talonarios(socio_id);

create table if not exists loteria_ingresos (
  id uuid primary key default gen_random_uuid(),
  talonario_id uuid not null references loteria_talonarios(id) on delete cascade,
  importe numeric(8,2) not null check (importe > 0),
  fecha date not null default current_date,
  nota text,
  creado_por_nombre text,
  created_at timestamptz not null default now()
);
create index if not exists loteria_ingresos_talonario on loteria_ingresos(talonario_id);

create table if not exists loteria_movimientos (
  id bigint generated always as identity primary key,
  campana_id uuid not null references loteria_campanas(id) on delete cascade,
  talonario_numero integer,
  texto text not null,
  creado_por_nombre text,
  created_at timestamptz not null default now()
);
create index if not exists loteria_movimientos_campana on loteria_movimientos(campana_id, created_at desc);

alter table loteria_campanas enable row level security;
alter table loteria_talonarios enable row level security;
alter table loteria_ingresos enable row level security;
alter table loteria_movimientos enable row level security;
drop policy if exists "la junta gestiona la loteria" on loteria_campanas;
create policy "la junta gestiona la loteria" on loteria_campanas for all using (is_admin()) with check (is_admin());
drop policy if exists "la junta gestiona los talonarios" on loteria_talonarios;
create policy "la junta gestiona los talonarios" on loteria_talonarios for all using (is_admin()) with check (is_admin());
drop policy if exists "la junta gestiona los ingresos de loteria" on loteria_ingresos;
create policy "la junta gestiona los ingresos de loteria" on loteria_ingresos for all using (is_admin()) with check (is_admin());
drop policy if exists "la junta ve el historial de loteria" on loteria_movimientos;
create policy "la junta ve el historial de loteria" on loteria_movimientos for select using (is_admin());

create or replace function _loteria_quien() returns text language sql stable security definer set search_path = public as $$
  select coalesce((select trim(nombre || ' ' || coalesce(apellidos, '')) from adultos where id = auth.uid()), 'Sistema');
$$;

create or replace function _loteria_ingresado(p_talonario uuid) returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(importe), 0) from loteria_ingresos where talonario_id = p_talonario;
$$;

-- 125 → «125 €», 12.5 → «12,50 €»
create or replace function _eur(p numeric) returns text language sql immutable as $$
  select case when p = trunc(p) then trunc(p)::text else replace(to_char(p, 'FM999999990.00'), '.', ',') end || ' €';
$$;

-- Reglas de cada talonario e historial de cambios
create or replace function loteria_talonario_cambia() returns trigger language plpgsql security definer set search_path = public as $$
declare
  c loteria_campanas;
  v_quien text := _loteria_quien();
  v_tit text;
begin
  select * into c from loteria_campanas where id = new.campana_id;
  if new.vendidas > c.participaciones_por_talonario then
    raise exception 'Un talonario tiene % participaciones: no se pueden vender %.', c.participaciones_por_talonario, new.vendidas;
  end if;
  new.titular_nombre := nullif(trim(new.titular_nombre), '');
  new.titular_movil := nullif(trim(new.titular_movil), '');
  if new.socio_id is not null and new.titular_nombre is null then
    raise exception 'Escribe el nombre de quien tiene el talonario %.', new.numero;
  end if;
  if new.vendidas > 0 and new.titular_nombre is null and tg_op = 'UPDATE' and old.titular_nombre is not null then
    raise exception 'El talonario % tiene % vendidas: no se puede dejar sin nadie (si lo tiene otra persona, cámbiale el nombre).', new.numero, new.vendidas;
  end if;
  if new.vendidas > 0 and new.titular_nombre is null then
    raise exception 'El talonario % no lo tiene nadie: asígnalo antes de apuntar ventas.', new.numero;
  end if;
  if tg_op = 'UPDATE' then
    if new.vendidas * c.precio < _loteria_ingresado(new.id) then
      raise exception 'Del talonario % ya se han ingresado %: no puede tener menos de % vendidas.',
        new.numero, _eur(_loteria_ingresado(new.id)), ceil(_loteria_ingresado(new.id) / c.precio);
    end if;
    if new.titular_nombre is null and old.titular_nombre is not null and _loteria_ingresado(new.id) > 0 then
      raise exception 'El talonario % ya tiene ingresos: no se puede dejar sin nadie.', new.numero;
    end if;
    new.updated_at := now();
    v_tit := coalesce(new.titular_nombre, 'nadie');
    if coalesce(new.titular_nombre, '') is distinct from coalesce(old.titular_nombre, '') then
      insert into loteria_movimientos (campana_id, talonario_numero, texto, creado_por_nombre)
      values (new.campana_id, new.numero, case when new.titular_nombre is null then 'Queda sin asignar (lo tenía ' || old.titular_nombre || ')'
        when old.titular_nombre is null then 'Se entrega a ' || new.titular_nombre
        else 'Pasa de ' || old.titular_nombre || ' a ' || new.titular_nombre end, v_quien);
    end if;
    if new.vendidas <> old.vendidas then
      insert into loteria_movimientos (campana_id, talonario_numero, texto, creado_por_nombre)
      values (new.campana_id, new.numero, 'Vendidas: ' || old.vendidas || ' → ' || new.vendidas || ' (' || v_tit || ')', v_quien);
    end if;
    if new.devuelto_en is distinct from old.devuelto_en then
      insert into loteria_movimientos (campana_id, talonario_numero, texto, creado_por_nombre)
      values (new.campana_id, new.numero, case when new.devuelto_en is null then 'Se anula la devolución'
        else 'Devuelto con ' || (c.participaciones_por_talonario - new.vendidas) || ' sin vender (' || v_tit || ')' end, v_quien);
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists loteria_talonario_cambia on loteria_talonarios;
create trigger loteria_talonario_cambia before insert or update on loteria_talonarios
  for each row execute function loteria_talonario_cambia();

create or replace function loteria_ingreso_cambia() returns trigger language plpgsql security definer set search_path = public as $$
declare
  t loteria_talonarios;
  c loteria_campanas;
  v_otros numeric;
begin
  select * into t from loteria_talonarios where id = coalesce(new.talonario_id, old.talonario_id);
  select * into c from loteria_campanas where id = t.campana_id;
  if tg_op = 'DELETE' then
    if t.id is null then return old; end if;   -- se está borrando el talonario o la campaña entera
    insert into loteria_movimientos (campana_id, talonario_numero, texto, creado_por_nombre)
    values (t.campana_id, t.numero, 'Se borra el ingreso de ' || _eur(old.importe) || ' del ' || to_char(old.fecha, 'DD/MM/YYYY'), _loteria_quien());
    return old;
  end if;
  v_otros := coalesce((select sum(importe) from loteria_ingresos where talonario_id = t.id and id <> new.id), 0);
  if v_otros + new.importe > t.vendidas * c.precio then
    raise exception 'Del talonario % hay % vendidas (%) y ya se han ingresado %: como mucho se pueden ingresar % más. Si se han vendido más, apúntalo antes.',
      t.numero, t.vendidas, _eur(t.vendidas * c.precio), _eur(v_otros), _eur(t.vendidas * c.precio - v_otros);
  end if;
  if tg_op = 'INSERT' then
    new.creado_por_nombre := _loteria_quien();
    insert into loteria_movimientos (campana_id, talonario_numero, texto, creado_por_nombre)
    values (t.campana_id, t.numero, 'Ingreso de ' || _eur(new.importe) || ' en la cuenta el ' || to_char(new.fecha, 'DD/MM/YYYY') || coalesce(' (' || t.titular_nombre || ')', ''), new.creado_por_nombre);
  end if;
  return new;
end;
$$;
drop trigger if exists loteria_ingreso_cambia on loteria_ingresos;
create trigger loteria_ingreso_cambia before insert or update or delete on loteria_ingresos
  for each row execute function loteria_ingreso_cambia();

-- Crear los talonarios de una campaña (o añadir más): del siguiente número
-- libre en adelante
create or replace function loteria_crear_talonarios(p_campana uuid, p_cuantos integer)
returns integer language plpgsql security definer set search_path = public as $$
declare v_desde integer;
begin
  if not is_admin() then raise exception 'Solo la Junta.'; end if;
  if p_cuantos is null or p_cuantos < 1 or p_cuantos > 1000 then raise exception 'Indica cuántos talonarios (de 1 a 1000).'; end if;
  select coalesce(max(numero), 0) + 1 into v_desde from loteria_talonarios where campana_id = p_campana;
  insert into loteria_talonarios (campana_id, numero) select p_campana, g from generate_series(v_desde, v_desde + p_cuantos - 1) g;
  insert into loteria_movimientos (campana_id, texto, creado_por_nombre)
  values (p_campana, 'Se crean los talonarios ' || v_desde || ' a ' || (v_desde + p_cuantos - 1), _loteria_quien());
  return p_cuantos;
end;
$$;
grant execute on function loteria_crear_talonarios(uuid, integer) to authenticated;

-- Las reglas de la campaña no cambian si ya hay ventas
create or replace function loteria_campana_cambia() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.precio <> old.precio or new.participaciones_por_talonario <> old.participaciones_por_talonario)
     and exists (select 1 from loteria_talonarios where campana_id = new.id and vendidas > 0) then
    raise exception 'Ya hay participaciones vendidas: no se puede cambiar el precio ni las participaciones por talonario.';
  end if;
  return new;
end;
$$;
drop trigger if exists loteria_campana_cambia on loteria_campanas;
create trigger loteria_campana_cambia before update on loteria_campanas
  for each row execute function loteria_campana_cambia();

-- Asignar un grupo de talonarios enteros a la misma persona, dando las
-- participaciones (de la 1 a la 300 → talonarios 1 a 12). No se puede
-- asignar parte de un talonario.
-- p_reasignar = false: los que ya tiene otra persona no se tocan.
-- p_reasignar = true:  pasan también a la nueva persona.
-- Devuelve cuántos talonarios se han asignado.
create or replace function loteria_asignar(p_campana uuid, p_desde integer, p_hasta integer,
  p_socio uuid, p_nombre text, p_movil text, p_entregado date default null, p_reasignar boolean default false)
returns integer language plpgsql security definer set search_path = public as $$
declare
  c loteria_campanas;
  v_t1 integer; v_t2 integer; v_hay integer; v_n integer;
  v_nombre text := nullif(trim(p_nombre), '');
begin
  if not is_admin() then raise exception 'Solo la Junta.'; end if;
  select * into c from loteria_campanas where id = p_campana;
  if c.id is null then raise exception 'La campaña no existe.'; end if;
  if v_nombre is null then raise exception 'Escribe el nombre de quien recibe los talonarios.'; end if;
  if p_desde is null or p_hasta is null or p_desde < 1 or p_hasta < p_desde then
    raise exception 'Indica de qué participación a qué participación.';
  end if;
  if (p_desde - 1) % c.participaciones_por_talonario <> 0 or p_hasta % c.participaciones_por_talonario <> 0 then
    raise exception 'Solo se pueden asignar talonarios enteros: la primera participación tiene que ser 1, %, %… y la última %, %, %…',
      c.participaciones_por_talonario + 1, 2 * c.participaciones_por_talonario + 1,
      c.participaciones_por_talonario, 2 * c.participaciones_por_talonario, 3 * c.participaciones_por_talonario;
  end if;
  v_t1 := (p_desde - 1) / c.participaciones_por_talonario + 1;
  v_t2 := p_hasta / c.participaciones_por_talonario;
  select count(*) into v_hay from loteria_talonarios where campana_id = p_campana and numero between v_t1 and v_t2;
  if v_hay < v_t2 - v_t1 + 1 then
    raise exception 'Hay talonarios entre el % y el % que no existen en esta campaña: añádelos antes.', v_t1, v_t2;
  end if;
  update loteria_talonarios
     set socio_id = p_socio, titular_nombre = v_nombre, titular_movil = nullif(trim(p_movil), ''),
         entregado_en = coalesce(p_entregado, current_date)
   where campana_id = p_campana and numero between v_t1 and v_t2
     and (p_reasignar or titular_nombre is null
          or (lower(titular_nombre) = lower(v_nombre) and socio_id is not distinct from p_socio));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
grant execute on function loteria_asignar(uuid, integer, integer, uuid, text, text, date, boolean) to authenticated;

-- Comenzar y cerrar la campaña (si se ejecutó una versión anterior de
-- esta migración, «cerrada» pasa a «cerrada_en»)
alter table loteria_campanas add column if not exists inicio date;
alter table loteria_campanas add column if not exists cerrada_en timestamptz;
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'loteria_campanas' and column_name = 'cerrada') then
    execute 'update loteria_campanas set cerrada_en = coalesce(cerrada_en, now()) where cerrada';
    execute 'alter table loteria_campanas drop column cerrada';
  end if;
end $$;
-- Solo una campaña abierta (comenzada y sin cerrar) a la vez
create unique index if not exists loteria_una_campana_abierta on loteria_campanas ((true)) where inicio is not null and cerrada_en is null;

-- La campaña abierta hoy, para la web pública (sin datos de la Junta)
-- De cada participación, la parte que es donativo para el AMPA (5 € = 4 € que se juegan + 1 € de donativo)
alter table loteria_campanas add column if not exists donativo numeric(6,2) not null default 1;
alter table loteria_campanas drop constraint if exists loteria_donativo_check;
alter table loteria_campanas add constraint loteria_donativo_check check (donativo >= 0 and donativo < precio);
drop function if exists loteria_publica();
create or replace function loteria_publica()
returns table (id uuid, nombre text, numeros text, precio numeric, donativo numeric, inicio date)
language sql stable security definer set search_path = public as $$
  select id, nombre, numeros, precio, donativo, inicio from loteria_campanas
   where inicio is not null and inicio <= (now() at time zone 'Europe/Madrid')::date and cerrada_en is null
   limit 1;
$$;
grant execute on function loteria_publica() to anon, authenticated;

-- Mensajes de «Quiero comprar Lotería». Los guarda la función
-- netlify/functions/loteria-mensaje.js (que también avisa por email).
create table if not exists loteria_mensajes (
  id uuid primary key default gen_random_uuid(),
  campana_id uuid references loteria_campanas(id) on delete cascade,
  socio_id uuid references socios(id) on delete set null,
  nombre text not null,
  apellidos text not null,
  email text not null,
  movil text not null,
  mensaje text not null,
  atendido_en timestamptz,
  nota_junta text,
  created_at timestamptz not null default now()
);
create index if not exists loteria_mensajes_campana on loteria_mensajes(campana_id, created_at desc);
alter table loteria_mensajes enable row level security;
drop policy if exists "la junta gestiona los mensajes de loteria" on loteria_mensajes;
create policy "la junta gestiona los mensajes de loteria" on loteria_mensajes for all using (is_admin()) with check (is_admin());

-- Historial: comenzar, cerrar y reabrir la campaña
create or replace function loteria_campana_historial() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.inicio is distinct from old.inicio then
    insert into loteria_movimientos (campana_id, texto, creado_por_nombre)
    values (new.id, case when new.inicio is null then 'Se anula el comienzo de la campaña'
      else 'Campaña comenzada: participaciones disponibles desde el ' || to_char(new.inicio, 'DD/MM/YYYY') end, _loteria_quien());
  end if;
  if new.cerrada_en is distinct from old.cerrada_en then
    insert into loteria_movimientos (campana_id, texto, creado_por_nombre)
    values (new.id, case when new.cerrada_en is null then 'Campaña reabierta' else 'Campaña cerrada' end, _loteria_quien());
  end if;
  return new;
end;
$$;
drop trigger if exists loteria_campana_historial on loteria_campanas;
create trigger loteria_campana_historial after update on loteria_campanas
  for each row execute function loteria_campana_historial();

-- Mensaje claro si ya hay otra campaña abierta
create or replace function loteria_campana_una_abierta() returns trigger language plpgsql security definer set search_path = public as $$
declare v_otra text;
begin
  if new.inicio is not null and new.cerrada_en is null then
    select nombre into v_otra from loteria_campanas where id <> new.id and inicio is not null and cerrada_en is null limit 1;
    if v_otra is not null then raise exception 'Ya hay otra campaña abierta («%»): ciérrala antes de comenzar esta.', v_otra; end if;
  end if;
  return new;
end;
$$;
drop trigger if exists loteria_campana_una_abierta on loteria_campanas;
create trigger loteria_campana_una_abierta before insert or update on loteria_campanas
  for each row execute function loteria_campana_una_abierta();
-- ==================================================================
-- VISITAS A LA WEB (estadísticas propias, sin cookies)
--  · Cada vez que alguien abre una página, la función
--    netlify/functions/visita.js apunta: la página, el día, si es una
--    familia socia, alguien de la Junta o un visitante, y un código
--    anónimo de la persona:
--      - socios y Junta: un código fijo sacado de su usuario (no se
--        guarda quién es), para contar personas distintas y cada cuánto
--        vuelven;
--      - visitantes: un código que cambia cada día (sacado de la IP y el
--        navegador, que no se guardan), como hacen las estadísticas que
--        no usan cookies. Un visitante que vuelve otro día cuenta como
--        persona nueva.
--  · Si la misma persona recarga la misma página en menos de 30 minutos,
--    cuenta una sola vez.
--  · Solo la Junta ve el resumen (admin-visitas.html). Se guarda 13 meses.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists visitas (
  id bigint generated always as identity primary key,
  creado timestamptz not null default now(),
  dia date not null default (now() at time zone 'Europe/Madrid')::date,
  pagina text not null,
  tipo text not null check (tipo in ('visitante', 'socio', 'junta')),
  persona text not null,
  movil boolean not null default false
);
create index if not exists visitas_dia on visitas(dia);
create index if not exists visitas_persona_pagina on visitas(persona, pagina, creado desc);
alter table visitas enable row level security;
-- Sin políticas: solo la función (con la clave de servicio) escribe, y la
-- Junta lee el resumen con visitas_resumen().

-- Resumen para la Junta entre dos días (incluidos)
create or replace function visitas_resumen(p_desde date, p_hasta date, p_con_junta boolean default false)
returns json language plpgsql stable security definer set search_path = public as $$
declare v json;
begin
  if not is_admin() then raise exception 'Solo la Junta.'; end if;
  with v as (
    select * from visitas where dia between p_desde and p_hasta and (p_con_junta or tipo <> 'junta')
  ),
  -- Para socios y Junta: en cuántos días distintos ha entrado cada persona
  frecuencia as (
    select tipo, persona, count(distinct dia) as dias, count(*) as visitas from v where tipo <> 'visitante' group by tipo, persona
  )
  select json_build_object(
    'totales', (select coalesce(json_agg(t), '[]') from (
        select tipo, count(*) as visitas, count(distinct persona) as personas, count(distinct (persona, dia)) as personas_dia,
               round(100.0 * count(*) filter (where movil) / nullif(count(*), 0)) as pct_movil
        from v group by tipo) t),
    'frecuencia', (select coalesce(json_agg(f), '[]') from (
        select tipo, count(*) as personas, round(avg(dias), 1) as media_dias, round(avg(visitas), 1) as media_visitas,
               count(*) filter (where dias = 1) as un_dia, count(*) filter (where dias between 2 and 4) as de_2_a_4, count(*) filter (where dias >= 5) as cinco_o_mas
        from frecuencia group by tipo) f),
    'por_dia', (select coalesce(json_agg(d order by d.dia), '[]') from (
        select dia, count(*) filter (where tipo = 'socio') as socios, count(*) filter (where tipo = 'visitante') as visitantes,
               count(*) filter (where tipo = 'junta') as junta, count(distinct persona) as personas
        from v group by dia) d),
    'por_pagina', (select coalesce(json_agg(p order by p.visitas desc), '[]') from (
        select pagina, count(*) as visitas, count(distinct (persona, dia)) as personas,
               count(*) filter (where tipo = 'socio') as socios, count(*) filter (where tipo = 'visitante') as visitantes,
               count(*) filter (where tipo = 'junta') as junta
        from v group by pagina) p)
  ) into v;
  return v;
end;
$$;
grant execute on function visitas_resumen(date, date, boolean) to authenticated;

-- Borrar las visitas de hace más de 13 meses (lo llama la función de vez en cuando)
create or replace function visitas_limpiar() returns void language sql security definer set search_path = public as $$
  delete from visitas where dia < (now() at time zone 'Europe/Madrid')::date - interval '13 months';
$$;
revoke execute on function visitas_limpiar() from public, anon, authenticated;

-- ==================================================================
-- HORA DE FIN DE LOS EVENTOS
--  · Los eventos pueden tener hora de fin (fecha_fin). Es obligatoria en
--    las ventas de lotería (de 18:00 a 20:00, por ejemplo) y opcional en
--    los demás.
--  · Un evento con hora de fin cuenta como terminado a esa hora; sin
--    ella, 3 horas después de empezar.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table eventos add column if not exists fecha_fin timestamptz;
alter table eventos drop constraint if exists eventos_fecha_fin_check;
alter table eventos add constraint eventos_fecha_fin_check check (fecha_fin is null or fecha is null or fecha_fin > fecha);

create or replace function eventos_validar_fin() returns trigger language plpgsql as $$
begin
  if new.plantilla = 'loteria' and new.fecha_fin is null
     and (tg_op = 'INSERT' or old.fecha_fin is not null or new.fecha is distinct from old.fecha) then
    raise exception 'Pon la hora de fin de la venta de lotería.';
  end if;
  if new.fecha_fin is not null and new.fecha is not null and new.fecha_fin <= new.fecha then
    raise exception 'La hora de fin tiene que ser después de la de comienzo.';
  end if;
  return new;
end;
$$;
drop trigger if exists eventos_validar_fin on eventos;
create trigger eventos_validar_fin before insert or update on eventos
  for each row execute function eventos_validar_fin();

-- ==================================================================
-- AVISOS Y CIRCULARES DEL BANCO DE UNIFORMES Y DEL BANCO DE LIBROS
--  · Desde la convocatoria abierta, la Junta puede avisar en el móvil a
--    las familias y preparar la circular (email en Borradores del buzón).
--  · Se guarda cuándo se avisó y a cuántas familias.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table uniformes_convocatorias add column if not exists aviso_push_en timestamptz;
alter table uniformes_convocatorias add column if not exists aviso_push_familias integer;
alter table prestamo_convocatorias add column if not exists aviso_push_en timestamptz;
alter table prestamo_convocatorias add column if not exists aviso_push_familias integer;

-- ==================================================================
-- HISTORIAL DE AVISOS Y CIRCULARES
--  · Cada «Avisar a las familias» (aviso en el móvil) y cada «Enviar
--    circular» (email a Borradores) de un evento o de una convocatoria del
--    Banco de Uniformes o del Banco de Libros queda apuntado: cuándo,
--    quién y a cuántas familias. Junto a los botones se ve cuántas veces se
--    ha hecho y cuándo fue la última.
--  · Lo escriben las funciones de Netlify; solo la Junta lo lee.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists difusiones (
  id bigint generated always as identity primary key,
  tipo text not null check (tipo in ('evento', 'uniformes', 'libros')),
  ref_id uuid not null,                 -- el evento o la convocatoria
  canal text not null check (canal in ('aviso', 'circular')),
  familias integer,                     -- en los avisos: familias con el aviso activado
  creado_por_nombre text,
  created_at timestamptz not null default now()
);
create index if not exists difusiones_ref on difusiones(tipo, ref_id, created_at desc);
alter table difusiones enable row level security;
drop policy if exists "la junta ve el historial de avisos y circulares" on difusiones;
create policy "la junta ve el historial de avisos y circulares" on difusiones for select using (is_admin());

-- Los avisos que ya se habían hecho antes de este historial (solo el último)
do $$ begin
  if exists (select 1 from information_schema.columns where table_name = 'eventos' and column_name = 'aviso_push_en') then
    insert into difusiones (tipo, ref_id, canal, familias, created_at)
    select 'evento', e.id, 'aviso', e.aviso_push_familias, e.aviso_push_en from eventos e
     where e.aviso_push_en is not null
       and not exists (select 1 from difusiones d where d.tipo = 'evento' and d.ref_id = e.id and d.canal = 'aviso');
  end if;
  if exists (select 1 from information_schema.columns where table_name = 'uniformes_convocatorias' and column_name = 'aviso_push_en') then
    insert into difusiones (tipo, ref_id, canal, familias, created_at)
    select 'uniformes', c.id, 'aviso', c.aviso_push_familias, c.aviso_push_en from uniformes_convocatorias c
     where c.aviso_push_en is not null and not exists (select 1 from difusiones d where d.tipo = 'uniformes' and d.ref_id = c.id and d.canal = 'aviso');
    insert into difusiones (tipo, ref_id, canal, familias, created_at)
    select 'libros', c.id, 'aviso', c.aviso_push_familias, c.aviso_push_en from prestamo_convocatorias c
     where c.aviso_push_en is not null and not exists (select 1 from difusiones d where d.tipo = 'libros' and d.ref_id = c.id and d.canal = 'aviso');
  end if;
end $$;

-- ==================================================================
-- HACER ADMIN A UN ADULTO (solo desde la cuenta principal)
--  · La cuenta principal es la del socio 0000. Sus adultos Admin son los
--    únicos que pueden hacer Admin a un adulto de otra familia socia, o
--    quitárselo (Panel → Socios, en la ficha de cada adulto).
--  · Admin es el adulto, no la familia: el otro adulto de esa familia
--    sigue siendo socio normal.
--  · Nadie más puede cambiar el rol: ni las familias ni el resto de la
--    Junta (antes, cualquier Admin podía hacerlo desde la consola).
--  · Los adultos del socio 0000 no pierden el Admin desde la web, y el
--    número 0000 no se puede cambiar ni dar a otra familia desde la web.
-- Se puede ejecutar varias veces.
-- ==================================================================
create or replace function es_admin_principal() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from adultos a join socios s on s.id = a.socio_id
                  where a.id = auth.uid() and a.role = 'admin' and s.numero_secuencial = '0000');
$$;
grant execute on function es_admin_principal() to authenticated;

-- El rol solo lo cambia la cuenta principal (o la base de datos / las
-- funciones de Netlify, sin sesión de usuario)
create or replace function proteger_rol_adulto() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.role is distinct from old.role and auth.uid() is not null and not es_admin_principal() then
    raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede hacer o quitar Admin.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_proteger_rol_adulto on adultos;
create trigger trg_proteger_rol_adulto before update on adultos
  for each row execute function proteger_rol_adulto();

-- Un adulto nuevo no puede nacer Admin desde la web (solo socio)
create or replace function proteger_rol_adulto_nuevo() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.role = 'admin' and auth.uid() is not null and not es_admin_principal() then
    raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede hacer Admin.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_proteger_rol_adulto_nuevo on adultos;
create trigger trg_proteger_rol_adulto_nuevo before insert on adultos
  for each row execute function proteger_rol_adulto_nuevo();

-- El número 0000 es el de la cuenta principal: no se cambia desde la web
create or replace function proteger_socio_0000() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.numero_secuencial is distinct from old.numero_secuencial
     and (old.numero_secuencial = '0000' or new.numero_secuencial = '0000') then
    raise exception 'El número 0000 es el de la cuenta principal del AMPA: no se puede cambiar ni dar a otra familia.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_proteger_socio_0000 on socios;
create trigger trg_proteger_socio_0000 before update on socios
  for each row execute function proteger_socio_0000();

-- Hacer o quitar Admin a un adulto
create or replace function adulto_cambiar_admin(p_adulto uuid, p_admin boolean)
returns void language plpgsql security definer set search_path = public as $$
declare a record;
begin
  if not es_admin_principal() then
    raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede hacer o quitar Admin.';
  end if;
  select ad.id, ad.role, ad.nombre, s.numero_secuencial, s.estado into a
    from adultos ad join socios s on s.id = ad.socio_id where ad.id = p_adulto;
  if a.id is null then raise exception 'Ese adulto no existe.'; end if;
  if a.id = auth.uid() then raise exception 'No puedes cambiar tu propio rol.'; end if;
  if a.numero_secuencial = '0000' then raise exception 'Los adultos de la cuenta principal siempre son Admin.'; end if;
  if p_admin and a.estado <> 'activa' then raise exception 'Solo se puede hacer Admin a un adulto de una familia socia activa.'; end if;
  update adultos set role = case when p_admin then 'admin' else 'socio' end where id = p_adulto;
end;
$$;
grant execute on function adulto_cambiar_admin(uuid, boolean) to authenticated;

-- ===================== DESAPUNTAR (copia de migracion-desapuntar.sql) =====================
-- ==================================================================
-- DESAPUNTAR DESDE EL PANEL DE LA JUNTA
--  · Al quitar la inscripción principal de una persona no socia (web
--    pública), se quitan también sus actividades de ese evento (las que
--    hizo en la misma inscripción, mismo grupo_id), igual que ya pasaba
--    con los adultos y alumnos socios.
-- Se puede ejecutar varias veces.
-- ==================================================================
create or replace function eventos_quitar_subactividades()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.actividad_id is null and not old.es_voluntario and old.tipo_miembro in ('adulto', 'alumno') then
    delete from evento_inscripciones i
    where i.evento_id = old.evento_id and i.actividad_id is not null and not i.es_voluntario
      and ((old.tipo_miembro = 'adulto' and i.adulto_id = old.adulto_id)
        or (old.tipo_miembro = 'alumno' and i.alumno_id = old.alumno_id));
  elsif old.actividad_id is null and old.tipo_miembro = 'publico' and old.grupo_id is not null then
    delete from evento_inscripciones i
    where i.evento_id = old.evento_id and i.actividad_id is not null and i.grupo_id = old.grupo_id;
  end if;
  return old;
end;
$$;

drop trigger if exists trg_eventos_quitar_subactividades on evento_inscripciones;
create trigger trg_eventos_quitar_subactividades
after delete on evento_inscripciones
for each row execute function eventos_quitar_subactividades();

-- ===================== ELIMINAR CUENTA (copia de migracion-eliminar-cuenta.sql) =====================
-- ==================================================================
-- ELIMINAR UNA CUENTA MAL CREADA (Panel → Socios → ficha)
--  · Las inscripciones a eventos hechas por la familia que no son de uno
--    de sus adultos o alumnos (invitados no socios que apuntó) se borran
--    con la cuenta. Antes impedían borrarla.
--  · El resto ya se borra en cascada (adultos, alumnos, peticiones,
--    justificantes…) o se queda sin la familia (donaciones, mensajes…).
-- Se puede ejecutar varias veces.
-- ==================================================================
do $$
declare v_nombre text;
begin
  for v_nombre in
    select c.conname from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any (c.conkey)
    where c.contype = 'f' and c.conrelid = 'public.evento_inscripciones'::regclass and a.attname = 'socio_id'
  loop
    execute format('alter table evento_inscripciones drop constraint %I', v_nombre);
  end loop;
  alter table evento_inscripciones add constraint evento_inscripciones_socio_id_fkey
    foreign key (socio_id) references socios(id) on delete cascade;
end $$;

-- ===================== INTENTOS DE CONFIRMAR DATOS (copia de migracion-confirmar-datos-intentos.sql) =====================
-- ==================================================================
-- POR QUÉ UNA FAMILIA NO TIENE LOS DATOS CONFIRMADOS
--  · Cada vez que una familia pulsa «Los datos de mi familia están bien»
--    en Mis datos queda apuntado el intento: si ha ido bien o qué le ha
--    fallado (por ejemplo, a qué alumno/a le falta el aula).
--  · confirmar_datos_familia() ya no da error: devuelve el motivo (o nada
--    si se ha confirmado), para poder guardar el intento.
--  · familias_sin_confirmar() (solo la Junta): las familias activas sin
--    los datos confirmados, con lo que les falta, sus intentos y cuándo
--    entraron en la web por última vez. Se ve en Panel → Listados.
--  · junta_confirmar_datos(socio): la Junta confirma los datos por la
--    familia (por ejemplo, después de revisarlos con ella por teléfono),
--    con las mismas reglas.
-- Se puede ejecutar varias veces.
-- ==================================================================

create table if not exists datos_confirmacion_intentos (
  id uuid primary key default gen_random_uuid(),
  socio_id uuid not null references socios(id) on delete cascade,
  adulto_id uuid references adultos(id) on delete set null,
  ok boolean not null,
  error text,
  por_la_junta boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists datos_confirmacion_intentos_socio_idx on datos_confirmacion_intentos (socio_id, created_at desc);
alter table datos_confirmacion_intentos enable row level security;
drop policy if exists "admins ven los intentos de confirmar datos" on datos_confirmacion_intentos;
create policy "admins ven los intentos de confirmar datos" on datos_confirmacion_intentos for select
  using (is_admin());

-- Qué le falta a cada alumno/a de la familia: «Marta (aula), Leo (curso y aula)»
create or replace function _faltan_datos_familia(p_socio uuid)
returns text language sql stable security definer set search_path = public as $$
  select string_agg(x.nombre || ' (' || x.faltan || ')', ', ' order by x.nombre)
  from (
    select al.nombre,
      regexp_replace(array_to_string(array_remove(array[
        case when coalesce(btrim(al.etapa), '') = '' then 'etapa' end,
        case when coalesce(btrim(al.curso), '') = '' then 'curso' end,
        case when coalesce(btrim(al.aula), '') = '' then 'aula' end], null), ', '), ', ([^,]*)$', ' y \1') as faltan
    from alumnos al
    where al.socio_id = p_socio
      and (coalesce(btrim(al.etapa), '') = '' or coalesce(btrim(al.curso), '') = '' or coalesce(btrim(al.aula), '') = '')
  ) x;
$$;
revoke all on function _faltan_datos_familia(uuid) from public, anon, authenticated;

drop function if exists confirmar_datos_familia();
create function confirmar_datos_familia()
returns text language plpgsql security definer set search_path = public as $$
declare v_socio uuid := mi_socio_id(); v_faltan text; v_error text;
begin
  if v_socio is null then return 'No se pudo identificar tu cuenta de socio.'; end if;
  v_faltan := _faltan_datos_familia(v_socio);
  if v_faltan is not null then
    v_error := 'Falta la etapa, el curso o el aula de: ' || v_faltan || '.';
    insert into datos_confirmacion_intentos (socio_id, adulto_id, ok, error) values (v_socio, auth.uid(), false, v_error);
    return v_error;
  end if;
  perform set_config('ampa.confirmando_datos', 'si', true);
  update socios set datos_revisados_en = now() where id = v_socio;
  perform set_config('ampa.confirmando_datos', '', true);
  insert into datos_confirmacion_intentos (socio_id, adulto_id, ok) values (v_socio, auth.uid(), true);
  return null;
end;
$$;
grant execute on function confirmar_datos_familia() to authenticated;

create or replace function junta_confirmar_datos(p_socio uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_faltan text;
begin
  if not coalesce(is_admin(), false) then raise exception 'Solo la Junta puede hacer esto.'; end if;
  v_faltan := _faltan_datos_familia(p_socio);
  if v_faltan is not null then
    return 'No se puede confirmar: falta la etapa, el curso o el aula de ' || v_faltan || '. Completadlo antes en la ficha de la familia.';
  end if;
  perform set_config('ampa.confirmando_datos', 'si', true);
  update socios set datos_revisados_en = now() where id = p_socio;
  perform set_config('ampa.confirmando_datos', '', true);
  insert into datos_confirmacion_intentos (socio_id, adulto_id, ok, por_la_junta) values (p_socio, auth.uid(), true, true);
  return null;
end;
$$;
grant execute on function junta_confirmar_datos(uuid) to authenticated;

drop function if exists familias_sin_confirmar();
create function familias_sin_confirmar()
returns table (socio_id uuid, numero text, adultos jsonb, faltan text, sin_alumnos boolean,
               ultimo_acceso timestamptz, intentos_fallidos integer, ultimo_intento timestamptz, ultimo_error text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not coalesce(is_admin(), false) then raise exception 'Solo la Junta puede ver esto.'; end if;
  return query
  select s.id, s.numero_socio_completo,
    (select jsonb_agg(jsonb_build_object('nombre', a.nombre, 'apellidos', a.apellidos, 'email', a.email, 'movil', a.movil)
                      order by a.created_at, a.id) from adultos a where a.socio_id = s.id),
    _faltan_datos_familia(s.id),
    not exists (select 1 from alumnos al where al.socio_id = s.id),
    (select max(u.last_sign_in_at) from auth.users u join adultos a on a.id = u.id where a.socio_id = s.id),
    (select count(*)::integer from datos_confirmacion_intentos i where i.socio_id = s.id and not i.ok),
    (select max(i.created_at) from datos_confirmacion_intentos i where i.socio_id = s.id),
    (select i.error from datos_confirmacion_intentos i where i.socio_id = s.id order by i.created_at desc limit 1)
  from socios s
  where s.estado = 'activa' and s.datos_revisados_en is null
  order by s.numero_secuencial nulls last;
end;
$$;
grant execute on function familias_sin_confirmar() to authenticated;

-- ===================== ENCUESTA DE LA MOCHILA (copia de migracion-mochila-encuesta.sql) =====================
-- ==================================================================
-- MOCHILA JUGONA EXPLORADORA: ENCUESTA AL DEVOLVERLA
--  · Al pulsar «Recibir mochila» se crea una encuesta para esa familia
--    (mochila_encuestas, con un enlace propio: token) y se le manda por
--    email (Netlify: mochila-encuesta-enviar).
--  · La familia abre mochila-encuesta.html?t=<token> (sin entrar en la
--    web): por cada juego, con su foto, cada miembro de la familia lo
--    valora (Le encantó / Bien / No le gustó) o marcan «No hemos jugado».
--  · Se guardan las edades de los alumnos/as en ese momento, para las
--    estadísticas por edad (de quien valora, o de los alumnos/as de la
--    familia). Las estadísticas se ven en Panel → Mochila.
-- Se puede ejecutar varias veces.
-- ==================================================================

create table if not exists mochila_encuestas (
  id uuid primary key default gen_random_uuid(),
  historial_id uuid unique references mochila_historial(id) on delete cascade,
  socio_id uuid references socios(id) on delete set null,
  nombre_familia text,
  email_contacto text,              -- familias no socias (las socias: los emails de sus adultos)
  token uuid not null unique default gen_random_uuid(),
  edades_alumnos integer[],         -- al responder: edades de los alumnos/as de la familia
  enviada_en timestamptz,
  respondida_en timestamptz,
  created_at timestamptz not null default now()
);
alter table mochila_encuestas enable row level security;
drop policy if exists "admins ven las encuestas de la mochila" on mochila_encuestas;
create policy "admins ven las encuestas de la mochila" on mochila_encuestas for select using (is_admin());

create table if not exists mochila_valoraciones (
  id uuid primary key default gen_random_uuid(),
  encuesta_id uuid not null references mochila_encuestas(id) on delete cascade,
  juego_id uuid not null references mochila_juegos(id) on delete cascade,
  no_jugado boolean not null default false,       -- la familia no jugó a este juego (una fila sin miembro)
  miembro text,                                   -- «Lucía», «Alumno/a de 7 años»...
  tipo_miembro text check (tipo_miembro in ('adulto', 'alumno')),
  edad integer,                                   -- de los alumnos/as, al responder
  valor smallint check (valor between 1 and 3),   -- 3 Le encantó · 2 Bien · 1 No le gustó
  check (no_jugado or (miembro is not null and tipo_miembro is not null and valor is not null))
);
create index if not exists mochila_valoraciones_juego_idx on mochila_valoraciones (juego_id);
alter table mochila_valoraciones enable row level security;
drop policy if exists "admins ven las valoraciones de la mochila" on mochila_valoraciones;
create policy "admins ven las valoraciones de la mochila" on mochila_valoraciones for select using (is_admin());

-- «Recibir mochila»: además, crea la encuesta de esa familia
create or replace function mochila_admin_devuelto(p_fecha_devolucion date default current_date)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  e mochila_cola; v_nombre text; v_numero text; v_hist uuid;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'la_tiene';
  if not found then raise exception 'Ninguna familia tiene la mochila ahora mismo.'; end if;
  if e.tipo = 'socio' then
    select s.numero_socio_completo, a.nombre || ' ' || a.apellidos into v_numero, v_nombre
    from socios s join adultos a on a.socio_id = s.id where s.id = e.socio_id order by a.created_at limit 1;
  else
    v_nombre := e.nombre_contacto;
  end if;
  insert into mochila_historial (tipo, socio_id, numero_socio_completo, nombre_familia, fecha_entrega, fecha_devolucion)
  values (e.tipo, e.socio_id, v_numero, coalesce(v_nombre, '(sin nombre)'), coalesce(e.fecha_entrega, p_fecha_devolucion), p_fecha_devolucion)
  returning id into v_hist;
  insert into mochila_encuestas (historial_id, socio_id, nombre_familia, email_contacto)
  values (v_hist, e.socio_id, coalesce(v_nombre, '(sin nombre)'), case when e.tipo = 'no_socio' then e.email_contacto end);
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  return v_hist;
end;
$$;
grant execute on function mochila_admin_devuelto(date) to authenticated;

-- Edad en años cumplidos en una fecha
create or replace function _edad_en(p_nacimiento date, p_dia date)
returns integer language sql immutable as $$
  select case when p_nacimiento is null then null else extract(year from age(p_dia, p_nacimiento))::integer end;
$$;

-- Lo que ve la familia al abrir el enlace (sin sesión: el token es la llave)
create or replace function mochila_encuesta_datos(p_token uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v mochila_encuestas;
begin
  select * into v from mochila_encuestas where token = p_token;
  if not found then raise exception 'Este enlace no es válido.'; end if;
  return jsonb_build_object(
    'nombre_familia', v.nombre_familia,
    'respondida', v.respondida_en is not null,
    'socia', v.socio_id is not null,
    'juegos', coalesce((select jsonb_agg(jsonb_build_object('id', j.id, 'nombre', j.nombre, 'foto_url', j.foto_url) order by j.orden, j.nombre)
                        from mochila_juegos j), '[]'::jsonb),
    'miembros', coalesce((
      select jsonb_agg(m order by m->>'orden') from (
        select jsonb_build_object('tipo', 'adulto', 'nombre', a.nombre, 'edad', null, 'orden', '1' || to_char(a.created_at, 'YYYYMMDDHH24MISS')) m
        from adultos a where a.socio_id = v.socio_id
        union all
        select jsonb_build_object('tipo', 'alumno', 'nombre', al.nombre, 'edad', _edad_en(al.fecha_nacimiento, current_date),
                                  'orden', '2' || coalesce(to_char(al.fecha_nacimiento, 'YYYYMMDD'), '99999999'))
        from alumnos al where al.socio_id = v.socio_id
      ) x), '[]'::jsonb)
  );
end;
$$;
grant execute on function mochila_encuesta_datos(uuid) to anon, authenticated;

-- Guardar la encuesta (una sola vez)
--   p_miembros: [{"tipo":"adulto"|"alumno","nombre":"Lucía","edad":7}, ...]
--   p_juegos:   [{"juego_id":"…","no_jugado":true} | {"juego_id":"…","valores":[3,null,2]}]  (un valor por miembro, en orden)
create or replace function mochila_encuesta_responder(p_token uuid, p_miembros jsonb, p_juegos jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare v mochila_encuestas; j jsonb; m jsonb; k integer; val smallint; n integer := 0;
begin
  select * into v from mochila_encuestas where token = p_token for update;
  if not found then raise exception 'Este enlace no es válido.'; end if;
  if v.respondida_en is not null then raise exception 'Esta encuesta ya está respondida. ¡Gracias!'; end if;
  if jsonb_typeof(p_miembros) <> 'array' or jsonb_array_length(p_miembros) = 0 or jsonb_array_length(p_miembros) > 12 then
    raise exception 'Indica quiénes habéis jugado.';
  end if;
  if jsonb_typeof(p_juegos) <> 'array' then raise exception 'Faltan las valoraciones.'; end if;

  for j in select * from jsonb_array_elements(p_juegos) loop
    if not exists (select 1 from mochila_juegos where id = (j->>'juego_id')::uuid) then continue; end if;
    if coalesce((j->>'no_jugado')::boolean, false) then
      insert into mochila_valoraciones (encuesta_id, juego_id, no_jugado) values (v.id, (j->>'juego_id')::uuid, true);
      n := n + 1;
      continue;
    end if;
    for k in 0 .. jsonb_array_length(p_miembros) - 1 loop
      val := nullif(j->'valores'->>k, '')::smallint;
      if val is null then continue; end if;   -- ese miembro no lo valoró
      if val not between 1 and 3 then raise exception 'Valoración no válida.'; end if;
      m := p_miembros->k;
      insert into mochila_valoraciones (encuesta_id, juego_id, miembro, tipo_miembro, edad, valor)
      values (v.id, (j->>'juego_id')::uuid, left(coalesce(nullif(btrim(m->>'nombre'), ''), case when m->>'tipo' = 'adulto' then 'Adulto' else 'Alumno/a' end), 60),
              case when m->>'tipo' = 'adulto' then 'adulto' else 'alumno' end,
              case when m->>'tipo' = 'adulto' then null else least(greatest(nullif(m->>'edad', '')::integer, 0), 25) end, val);
      n := n + 1;
    end loop;
  end loop;
  if n = 0 then raise exception 'Valora al menos un juego, o marca «No hemos jugado».'; end if;

  update mochila_encuestas set respondida_en = now(),
    edades_alumnos = (select array_agg(least(greatest((x->>'edad')::integer, 0), 25) order by (x->>'edad')::integer)
                      from jsonb_array_elements(p_miembros) x where x->>'tipo' <> 'adulto' and nullif(x->>'edad', '') is not null)
  where id = v.id;
end;
$$;
grant execute on function mochila_encuesta_responder(uuid, jsonb, jsonb) to anon, authenticated;

-- ===================== CURSO TODO EL AÑO (copia de migracion-curso-todo-el-anio.sql) =====================
-- ==================================================================
-- CURSO DE WARHAMMER: INSCRIPCIÓN ABIERTA TODO EL AÑO
--  · La inscripción es al curso entero (no por sesiones) y está siempre
--    abierta mientras queden plazas: un curso (plantilla 'warhammer') no
--    tiene fechas de apertura ni de cierre, ni sorteo.
--  · Arregla los cursos que ya tengan alguna de esas fechas.
-- Se puede ejecutar varias veces.
-- ==================================================================
create or replace function eventos_curso_todo_el_anio()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.plantilla = 'warhammer' then
    new.fecha_apertura_socios := null;
    new.fecha_apertura_no_socios := null;
    new.fecha_cierre_inscripcion := null;
    new.metodo_asignacion := 'aforo';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_curso_todo_el_anio on eventos;
create trigger trg_eventos_curso_todo_el_anio before insert or update on eventos
  for each row execute function eventos_curso_todo_el_anio();

update eventos set fecha_apertura_socios = null, fecha_apertura_no_socios = null, fecha_cierre_inscripcion = null, metodo_asignacion = 'aforo'
where plantilla = 'warhammer'
  and (fecha_apertura_socios is not null or fecha_apertura_no_socios is not null or fecha_cierre_inscripcion is not null or metodo_asignacion <> 'aforo');

-- ===================== UNIFORMES: PUBLICAR RESULTADOS (copia de migracion-uniformes-publicar.sql) =====================
-- ==================================================================
-- BANCO DE UNIFORMES: EL RESULTADO DEL REPARTO NO SE VE HASTA PUBLICARLO
--  · Mientras la convocatoria está «Repartida» (la Junta lo revisa y aún
--    puede cambiarlo), las familias no pueden leer sus pedidos de esa
--    convocatoria, ni desde la web ni desde la consola del navegador.
--    Los ven otra vez cuando la Junta pulsa «Publicar resultados y cerrar»
--    (estado 'finalizada').
--  · uniformes_he_pedido(convocatoria): si la familia pidió algo en esa
--    convocatoria (para decirle que el reparto está en marcha), sin
--    enseñar el resultado.
-- Se puede ejecutar varias veces.
-- ==================================================================
drop policy if exists "socios ven sus propios pedidos de uniformes" on uniformes_pedidos;
create policy "socios ven sus propios pedidos de uniformes" on uniformes_pedidos for select
  using (
    socio_id = mi_socio_id()
    and exists (select 1 from uniformes_convocatorias c where c.id = convocatoria_id and c.estado <> 'repartida')
  );

create or replace function uniformes_he_pedido(p_convocatoria uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from uniformes_pedidos
                 where convocatoria_id = p_convocatoria and socio_id = mi_socio_id() and prioridad in (1, 2, 3));
$$;
grant execute on function uniformes_he_pedido(uuid) to authenticated;

-- ===================== UNIFORMES: EMAIL DE RECOGIDA (copia de migracion-uniformes-recogida.sql) =====================
-- ==================================================================
-- BANCO DE UNIFORMES: EMAIL DE RECOGIDA
--  · Después de publicar los resultados, la Junta manda a las familias
--    que pidieron uniformes un email con cuándo y dónde recogerlos y qué
--    ha recibido cada alumno/a (Netlify: uniformes-recogida-avisar).
--  · Queda en el historial (difusiones, canal 'recogida').
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table difusiones drop constraint if exists difusiones_canal_check;
alter table difusiones add constraint difusiones_canal_check check (canal in ('aviso', 'circular', 'recogida'));

-- ===================== UNIFORMES: ENVÍOS DE RECOGIDA (copia de migracion-uniformes-recogida-envios.sql) =====================
-- ==================================================================
-- BANCO DE UNIFORMES: EMAIL DE RECOGIDA POR TANDAS
--  · El email de recogida se envía en tandas de pocas familias (cada
--    llamada a Netlify tiene 10 s). Aquí queda a qué familias ya se les ha
--    enviado en cada envío: si algo falla y se repite, no le llega dos veces.
-- Se puede ejecutar varias veces.
-- ==================================================================
create table if not exists uniformes_recogida_enviados (
  envio_id uuid not null,
  convocatoria_id uuid not null references uniformes_convocatorias(id) on delete cascade,
  socio_id uuid not null references socios(id) on delete cascade,
  enviado_en timestamptz not null default now(),
  primary key (envio_id, socio_id)
);
alter table uniformes_recogida_enviados enable row level security;
drop policy if exists "admins ven los envios de recogida" on uniformes_recogida_enviados;
create policy "admins ven los envios de recogida" on uniformes_recogida_enviados for select using (is_admin());

-- ===================== NOMBRES ESTANDARIZADOS (copia de migracion-nombres-normalizados.sql) =====================
-- ==================================================================
-- NOMBRES ESTANDARIZADOS
--  · Todos los nombres y apellidos de personas se guardan con la primera
--    letra de cada palabra en mayúscula y el resto en minúscula, sin
--    espacios de más:  «mARIA  jose  GARCIA-lopez» → «Maria Jose Garcia-Lopez».
--  · Las partículas en medio del nombre van en minúscula, como se escriben:
--    «JOSE DE LA FUENTE» → «Jose de la Fuente», «MARIA DEL MAR» → «Maria del Mar».
--  · Lo hace la base de datos al guardar (venga de la web, del panel, de
--    una importación o de una función de Netlify) y se corrige lo que ya hay.
--  · No toca los acentos: si alguien escribe «Maria» sin tilde, se queda así.
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function normalizar_nombre(p text)
returns text language plpgsql immutable as $$
declare
  palabras text[];
  k integer;
  particulas constant text[] := array['de', 'del', 'la', 'las', 'los', 'y', 'e', 'i'];
begin
  if p is null then return null; end if;
  p := btrim(regexp_replace(p, '\s+', ' ', 'g'));
  if p = '' then return p; end if;
  -- «maría-josé o'connor» → «María-José O'Connor» (cada palabra, también tras guion o apóstrofo)
  palabras := string_to_array(initcap(lower(p)), ' ');
  for k in 2 .. coalesce(array_length(palabras, 1), 0) loop
    if lower(palabras[k]) = any (particulas) then palabras[k] := lower(palabras[k]); end if;
  end loop;
  return array_to_string(palabras, ' ');
end;
$$;

-- Trigger genérico: normaliza las columnas que se le pasan
create or replace function normalizar_nombres_trigger()
returns trigger language plpgsql as $$
declare
  fila jsonb := to_jsonb(new);
  col text;
begin
  foreach col in array tg_argv loop
    if fila ? col and jsonb_typeof(fila -> col) = 'string' then
      fila := jsonb_set(fila, array[col], to_jsonb(normalizar_nombre(fila ->> col)));
    end if;
  end loop;
  new := jsonb_populate_record(new, fila);
  return new;
end;
$$;

-- «trg_aa_…»: se ejecuta antes que el resto de triggers de la tabla (van por orden alfabético)
do $$
declare
  t record;
begin
  for t in select * from (values
    ('adultos',              array['nombre', 'apellidos']),
    ('alumnos',              array['nombre', 'apellidos']),
    ('evento_inscripciones', array['nombre_invitado', 'apellidos_invitado', 'nombre_contacto', 'responsable_nombre',
                                   'alumno_nombre', 'alumno_apellidos', 'recoge_nombre', 'recoge_apellidos']),
    ('mochila_cola',         array['nombre_contacto']),
    ('comentarios',          array['nombre_contacto']),
    ('donaciones',           array['nombre']),
    ('loteria_talonarios',   array['titular_nombre']),
    ('loteria_mensajes',     array['nombre', 'apellidos'])
  ) as x(tabla, columnas)
  loop
    if to_regclass('public.' || t.tabla) is null then continue; end if;
    -- solo las columnas que existen en esa tabla
    t.columnas := array(select c from unnest(t.columnas) c
                        where exists (select 1 from information_schema.columns
                                      where table_schema = 'public' and table_name = t.tabla and column_name = c));
    if coalesce(array_length(t.columnas, 1), 0) = 0 then continue; end if;
    execute format('drop trigger if exists trg_aa_normalizar_nombres on %I', t.tabla);
    execute format('create trigger trg_aa_normalizar_nombres before insert or update of %s on %I
                    for each row execute function normalizar_nombres_trigger(%s)',
                   (select string_agg(quote_ident(c), ', ') from unnest(t.columnas) c), t.tabla,
                   (select string_agg(quote_literal(c), ', ') from unnest(t.columnas) c));
    -- Corregir lo que ya hay (solo las filas que cambian)
    execute format('update %I set %s where %s', t.tabla,
                   (select string_agg(format('%1$I = normalizar_nombre(%1$I)', c), ', ') from unnest(t.columnas) c),
                   (select string_agg(format('%1$I is distinct from normalizar_nombre(%1$I)', c), ' or ') from unnest(t.columnas) c));
  end loop;
end $$;

-- ===================== UNIFORMES: ENTREGAS (copia de migracion-uniformes-entregas.sql) =====================
-- ==================================================================
-- BANCO DE UNIFORMES: ENTREGAS Y DEVOLUCIÓN AL STOCK
--  · Con los resultados publicados, la Junta marca qué prendas se han
--    entregado (y quién y cuándo).
--  · «Devolver al stock lo no entregado»: las prendas asignadas que no se
--    han recogido vuelven al stock (queda en el historial de movimientos)
--    y dejan de salir a la familia como suyas.
-- Se puede ejecutar varias veces.
-- ==================================================================
alter table uniformes_pedidos add column if not exists entregado_en timestamptz;
alter table uniformes_pedidos add column if not exists entregado_por text;
alter table uniformes_pedidos add column if not exists devuelto_stock_en timestamptz;

-- Marcar (o desmarcar) una prenda como entregada
create or replace function uniformes_marcar_entregado(p_pedido uuid, p_entregado boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v uniformes_pedidos; v_estado text; v_nombre text;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select * into v from uniformes_pedidos where id = p_pedido for update;
  if not found then raise exception 'Ese pedido no existe.'; end if;
  select estado into v_estado from uniformes_convocatorias where id = v.convocatoria_id;
  if v_estado <> 'finalizada' then raise exception 'Primero publica los resultados del reparto.'; end if;
  if v.estado <> 'asignado' then raise exception 'Esa prenda no está asignada.'; end if;
  if v.devuelto_stock_en is not null then raise exception 'Esa prenda ya se devolvió al stock.'; end if;
  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  update uniformes_pedidos
    set entregado_en = case when p_entregado then now() end,
        entregado_por = case when p_entregado then v_nombre end
  where id = p_pedido;
end;
$$;
grant execute on function uniformes_marcar_entregado(uuid, boolean) to authenticated;

-- Las asignadas y no entregadas vuelven al stock. Devuelve cuántas.
create or replace function uniformes_devolver_no_entregados(p_convocatoria uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare v_estado text; v_nombre text; r record; n integer := 0; v_stock integer;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select estado into v_estado from uniformes_convocatorias where id = p_convocatoria for update;
  if v_estado is distinct from 'finalizada' then raise exception 'Primero publica los resultados del reparto.'; end if;
  select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
  for r in
    select p.id, p.prenda_id, c.tipo, c.talla
    from uniformes_pedidos p join prendas_catalogo c on c.id = p.prenda_id
    where p.convocatoria_id = p_convocatoria and p.estado = 'asignado'
      and p.entregado_en is null and p.devuelto_stock_en is null
    for update of p
  loop
    update prendas_catalogo set stock = stock + 1 where id = r.prenda_id returning stock into v_stock;
    insert into prendas_movimientos (tipo, talla, cantidad, stock_resultante, motivo, creado_por_nombre)
    values (r.tipo, r.talla, 1, v_stock, 'No recogida en el reparto: vuelve al stock', v_nombre);
    update uniformes_pedidos set devuelto_stock_en = now() where id = r.id;
    n := n + 1;
  end loop;
  return n;
end;
$$;
grant execute on function uniformes_devolver_no_entregados(uuid) to authenticated;

-- ==================================================================
-- CABALGATA: POSTULARSE A UN PUESTO
--  · Al crear o editar la Cabalgata se marcan los puestos a los que se
--    pueden postular los adultos socios (eventos.puestos):
--      responsable  Responsable del Evento (1)
--      baltasar     Rey Baltasar (1)
--      gaspar       Rey Gaspar (1)
--      melchor      Rey Melchor (1)
--      paje         Paje Real (2)
--  · Cada adulto se postula como mucho a un puesto por evento.
--  · Acompañante de un alumno/a, Responsable, Rey y Paje son excluyentes:
--    quien acompaña a un alumno/a no puede postularse a ningún puesto, y
--    quien se ha postulado no puede apuntarse como acompañante. Si la
--    pareja no sale en el sorteo, deja de contar como acompañante.
--  · La Junta elige entre los postulados (estado 'elegido'), como mucho
--    las plazas de cada puesto.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists puestos text[];

create table if not exists evento_postulaciones (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  puesto text not null check (puesto in ('responsable', 'baltasar', 'gaspar', 'melchor', 'paje')),
  socio_id uuid not null references socios(id) on delete cascade,
  adulto_id uuid not null references adultos(id) on delete cascade,
  estado text not null default 'postulado' check (estado in ('postulado', 'elegido')),
  created_at timestamptz not null default now(),
  unique (evento_id, adulto_id)
);
create index if not exists evento_postulaciones_evento_idx on evento_postulaciones (evento_id, puesto);
alter table evento_postulaciones enable row level security;

drop policy if exists "familias ven sus postulaciones" on evento_postulaciones;
create policy "familias ven sus postulaciones" on evento_postulaciones for select using (socio_id = mi_socio_id());
drop policy if exists "familias se postulan" on evento_postulaciones;
create policy "familias se postulan" on evento_postulaciones for insert
  with check (socio_id = mi_socio_id() and estado = 'postulado');
drop policy if exists "familias retiran su postulacion" on evento_postulaciones;
create policy "familias retiran su postulacion" on evento_postulaciones for delete using (socio_id = mi_socio_id());
drop policy if exists "admins gestionan las postulaciones" on evento_postulaciones;
create policy "admins gestionan las postulaciones" on evento_postulaciones for all using (is_admin()) with check (is_admin());

create or replace function _nombre_puesto(p text)
returns text language sql immutable as $$
  select case p when 'responsable' then 'Responsable del Evento' when 'baltasar' then 'Rey Baltasar'
    when 'gaspar' then 'Rey Gaspar' when 'melchor' then 'Rey Melchor' when 'paje' then 'Paje Real' else p end;
$$;

-- ¿Este adulto acompaña a un alumno/a en el evento (y la pareja no ha quedado fuera del sorteo)?
create or replace function _acompana_alumno(p_evento uuid, p_adulto uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from evento_inscripciones a
    join evento_inscripciones n on n.grupo_id = a.grupo_id and n.evento_id = a.evento_id and n.tipo_miembro = 'alumno'
    where a.evento_id = p_evento and a.adulto_id = p_adulto and a.tipo_miembro = 'adulto'
      and a.actividad_id is null and not a.es_voluntario and a.grupo_id is not null
      and a.estado <> 'no_ganador' and n.estado <> 'no_ganador');
$$;

create or replace function evento_postulaciones_reglas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  e eventos;
  v_admin boolean := coalesce(is_admin(), false);
  v_elegidos integer;
begin
  if tg_op = 'DELETE' then
    if not v_admin then
      if old.estado = 'elegido' then
        raise exception 'Ya os ha elegido la Junta para ese puesto. Si no podéis, escribid a la Junta.';
      end if;
      select * into e from eventos where id = old.evento_id;
      if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
        raise exception 'El plazo para postularse ya ha terminado.';
      end if;
    end if;
    return old;
  end if;

  select * into e from eventos where id = new.evento_id;
  if not found then raise exception 'Evento no encontrado.'; end if;
  if not (new.puesto = any (coalesce(e.puestos, '{}'))) then
    raise exception 'En este evento no se puede postular a %.', _nombre_puesto(new.puesto);
  end if;
  if not exists (select 1 from adultos where id = new.adulto_id and socio_id = new.socio_id) then
    raise exception 'Ese adulto no es de la familia.';
  end if;

  if tg_op = 'INSERT' and not v_admin then
    if e.fecha_apertura_socios is not null and e.fecha_apertura_socios > now() then
      raise exception 'Todavía no se puede postular: la inscripción no está abierta.';
    end if;
    if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
      raise exception 'El plazo para postularse ya ha terminado.';
    end if;
  end if;

  if exists (select 1 from evento_postulaciones p where p.evento_id = new.evento_id and p.adulto_id = new.adulto_id and p.id <> new.id) then
    raise exception 'Cada persona puede postularse a un solo puesto.';
  end if;
  if _acompana_alumno(new.evento_id, new.adulto_id) then
    raise exception 'Va como acompañante de un alumno/a: no puede postularse a ningún puesto.';
  end if;

  if new.estado = 'elegido' and (tg_op = 'INSERT' or old.estado is distinct from 'elegido' or old.puesto is distinct from new.puesto) then
    select count(*) into v_elegidos from evento_postulaciones
    where evento_id = new.evento_id and puesto = new.puesto and estado = 'elegido' and id <> new.id;
    if v_elegidos >= (case when new.puesto = 'paje' then 2 else 1 end) then
      raise exception 'Ya están elegidas todas las plazas de %.', _nombre_puesto(new.puesto);
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_postulaciones_reglas on evento_postulaciones;
create trigger trg_evento_postulaciones_reglas before insert or update or delete on evento_postulaciones
  for each row execute function evento_postulaciones_reglas();

-- Al revés: quien se ha postulado a un puesto no puede apuntarse como acompañante
create or replace function evento_inscripciones_postulados()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_puesto text;
begin
  if new.grupo_id is null or new.actividad_id is not null or new.es_voluntario or new.estado = 'no_ganador' then return new; end if;
  select p.puesto into v_puesto
  from evento_postulaciones p
  where p.evento_id = new.evento_id
    and p.adulto_id in (
      -- el adulto que se apunta con un alumno/a, o el adulto del grupo al que se añade un alumno/a
      select new.adulto_id where new.tipo_miembro = 'adulto'
        and exists (select 1 from evento_inscripciones n where n.grupo_id = new.grupo_id and n.tipo_miembro = 'alumno' and n.id <> new.id)
      union
      select a.adulto_id from evento_inscripciones a
      where new.tipo_miembro = 'alumno' and a.grupo_id = new.grupo_id and a.tipo_miembro = 'adulto' and a.id <> new.id)
  limit 1;
  if v_puesto is not null then
    raise exception 'Se ha postulado como %: no puede ir como acompañante de un alumno/a.', _nombre_puesto(v_puesto);
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_inscripciones_postulados on evento_inscripciones;
create trigger trg_evento_inscripciones_postulados before insert or update of grupo_id, adulto_id, alumno_id, estado on evento_inscripciones
  for each row execute function evento_inscripciones_postulados();

-- Panel de la Junta: postulaciones de un evento con el nombre, nº de socio y móvil
create or replace function evento_postulaciones_junta(p_evento uuid)
returns table (id uuid, puesto text, estado text, adulto_id uuid, nombre text, apellidos text, movil text, email text,
               numero_socio text, acompana boolean, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not coalesce(is_admin(), false) then raise exception 'Solo la Junta puede ver esto.'; end if;
  return query
  select p.id, p.puesto, p.estado, p.adulto_id, a.nombre, a.apellidos, a.movil, a.email, s.numero_socio_completo,
         _acompana_alumno(p.evento_id, p.adulto_id), p.created_at
  from evento_postulaciones p join adultos a on a.id = p.adulto_id join socios s on s.id = p.socio_id
  where p.evento_id = p_evento
  order by p.created_at;
end;
$$;
grant execute on function evento_postulaciones_junta(uuid) to authenticated;


-- ==================================================================
-- CABALGATA: PLAZAS RESERVADAS Y SORTEO DE LOS PUESTOS
-- Requiere migracion-cabalgata-puestos.sql.
--  · Al crear el evento se pueden reservar plazas de alumnos
--    (eventos.plazas_reservadas) y pajes (eventos.pajes_reservados).
--    Las plazas reservadas no se sortean: la Junta las asigna a mano a
--    una pareja (alumno/a socio con un adulto de su familia), se haya
--    apuntado o no. A sorteo van aforo_total - plazas_reservadas.
--  · Las inscripciones que da la Junta llevan asignada_a_mano (y
--    creada_por_junta si la familia no se había apuntado). La familia
--    no puede quitarlas ni crearlas.
--  · Los puestos (Responsable, Reyes, Pajes) se sortean entre los
--    postulados con el sorteo del evento (estado 'elegido' o
--    'no_elegido'). Antes del sorteo la Junta solo puede elegir a mano
--    los pajes reservados; después, puede cambiar a quien haga falta.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists plazas_reservadas integer not null default 0;
alter table eventos add column if not exists pajes_reservados integer not null default 0;
alter table eventos drop constraint if exists eventos_plazas_reservadas_check;
alter table eventos add constraint eventos_plazas_reservadas_check
  check (plazas_reservadas >= 0 and (aforo_total is null or plazas_reservadas <= aforo_total));
alter table eventos drop constraint if exists eventos_pajes_reservados_check;
alter table eventos add constraint eventos_pajes_reservados_check check (pajes_reservados between 0 and 2);

alter table evento_inscripciones add column if not exists asignada_a_mano boolean not null default false;
alter table evento_inscripciones add column if not exists creada_por_junta boolean not null default false;

alter table evento_postulaciones drop constraint if exists evento_postulaciones_estado_check;
alter table evento_postulaciones add constraint evento_postulaciones_estado_check
  check (estado in ('postulado', 'elegido', 'no_elegido'));

-- Plazas que da la Junta: solo ella, y como mucho las reservadas
create or replace function evento_inscripciones_reservadas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_admin boolean := auth.uid() is null or coalesce(is_admin(), false);
  v_reservadas integer;
  v_usadas integer;
begin
  if tg_op = 'DELETE' then
    if not v_admin and old.asignada_a_mano then
      raise exception 'Esta plaza os la ha dado la Junta. Si no podéis ir, escribid a la Junta.';
    end if;
    return old;
  end if;
  if not v_admin then
    if tg_op = 'INSERT' and (new.estado <> 'pendiente' or new.asignada_a_mano or new.creada_por_junta) then
      raise exception 'Esta inscripción no se puede hacer así.';
    end if;
    if tg_op = 'UPDATE' and (new.asignada_a_mano is distinct from old.asignada_a_mano or new.creada_por_junta is distinct from old.creada_por_junta) then
      raise exception 'Esta inscripción no se puede cambiar.';
    end if;
    return new;
  end if;
  if new.asignada_a_mano and new.tipo_miembro = 'alumno' and new.actividad_id is null and not new.es_voluntario
     and (tg_op = 'INSERT' or not old.asignada_a_mano) then
    select plazas_reservadas into v_reservadas from eventos where id = new.evento_id;
    select count(*) into v_usadas from evento_inscripciones
    where evento_id = new.evento_id and asignada_a_mano and tipo_miembro = 'alumno' and actividad_id is null and id <> new.id;
    if v_usadas >= coalesce(v_reservadas, 0) then
      raise exception 'Ya están asignadas todas las plazas reservadas (%).', coalesce(v_reservadas, 0);
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_inscripciones_reservadas on evento_inscripciones;
create trigger trg_evento_inscripciones_reservadas before insert or update or delete on evento_inscripciones
  for each row execute function evento_inscripciones_reservadas();

-- Reglas de las postulaciones, con el sorteo de los puestos
create or replace function evento_postulaciones_reglas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  e eventos;
  v_admin boolean := coalesce(is_admin(), false);
  v_elegidos integer;
  v_max integer;
begin
  if tg_op = 'DELETE' then
    if not v_admin then
      select * into e from eventos where id = old.evento_id;
      if old.estado = 'elegido' then
        raise exception 'Ya tiene el puesto de %. Si no podéis, escribid a la Junta.', _nombre_puesto(old.puesto);
      end if;
      if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
      if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
        raise exception 'El plazo para postularse ya ha terminado.';
      end if;
    end if;
    return old;
  end if;

  select * into e from eventos where id = new.evento_id;
  if not found then raise exception 'Evento no encontrado.'; end if;
  if not (new.puesto = any (coalesce(e.puestos, '{}'))) then
    raise exception 'En este evento no se puede postular a %.', _nombre_puesto(new.puesto);
  end if;
  if not exists (select 1 from adultos where id = new.adulto_id and socio_id = new.socio_id) then
    raise exception 'Ese adulto no es de la familia.';
  end if;

  if tg_op = 'INSERT' and not v_admin then
    if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
    if e.fecha_apertura_socios is not null and e.fecha_apertura_socios > now() then
      raise exception 'Todavía no se puede postular: la inscripción no está abierta.';
    end if;
    if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
      raise exception 'El plazo para postularse ya ha terminado.';
    end if;
  end if;

  if exists (select 1 from evento_postulaciones p where p.evento_id = new.evento_id and p.adulto_id = new.adulto_id and p.id <> new.id) then
    raise exception 'Cada persona puede postularse a un solo puesto.';
  end if;
  if _acompana_alumno(new.evento_id, new.adulto_id) then
    raise exception 'Va como acompañante de un alumno/a: no puede postularse a ningún puesto.';
  end if;

  if new.estado = 'elegido' and (tg_op = 'INSERT' or old.estado is distinct from 'elegido' or old.puesto is distinct from new.puesto) then
    -- Antes del sorteo, a mano solo los pajes reservados; después, todas las plazas del puesto
    v_max := case when e.sorteo_realizado then (case when new.puesto = 'paje' then 2 else 1 end)
                  when new.puesto = 'paje' then e.pajes_reservados else 0 end;
    select count(*) into v_elegidos from evento_postulaciones
    where evento_id = new.evento_id and puesto = new.puesto and estado = 'elegido' and id <> new.id;
    if v_elegidos >= v_max then
      if not e.sorteo_realizado and v_max = 0 then
        raise exception '% se sortea: no se puede asignar a mano antes del sorteo.', _nombre_puesto(new.puesto);
      end if;
      raise exception 'Ya están asignadas todas las plazas de %.', _nombre_puesto(new.puesto);
    end if;
  end if;
  return new;
end;
$$;


-- ==================================================================
-- BANCO DE LIBROS: RESERVAR UN EJEMPLAR PARA UN ALUMNO/A
--  · La Junta puede reservar a mano un ejemplar disponible para un
--    alumno/a (lo mismo que hace el reparto): a la familia le aparece
--    como asignado, pendiente de recoger. Si el alumno/a tiene una
--    petición sin ejemplar de ese libro en la convocatoria, se le asigna
--    a esa petición; si no, queda como préstamo a mano sin entregar.
--  · Un ejemplar reservado solo se puede prestar (entregar) a ese
--    alumno/a; al entregarlo pasa a prestado.
--  · Quitar la reserva deja el ejemplar disponible.
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function prestamo_admin_reservar(p_ejemplar_id uuid, p_alumno_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_ej libros_ejemplares;
  v_al alumnos;
  v_item uuid;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_ej from libros_ejemplares where id = p_ejemplar_id for update;
  if not found then raise exception 'El ejemplar no existe.'; end if;
  if v_ej.estado <> 'disponible' then raise exception 'Ese ejemplar no está disponible.'; end if;
  select * into v_al from alumnos where id = p_alumno_id;
  if not found then raise exception 'El alumno/a no existe.'; end if;
  if exists (select 1 from prestamo_items where alumno_id = v_al.id and libro_id = v_ej.libro_id and estado = 'asignado'
             and ejemplar_id is not null and fecha_devolucion is null) then
    raise exception '% ya tiene un ejemplar de este libro reservado o prestado.', v_al.nombre;
  end if;

  -- Su petición de ese libro en la convocatoria, si la tiene sin ejemplar
  select i.id into v_item from prestamo_items i join prestamo_convocatorias c on c.id = i.convocatoria_id
  where i.alumno_id = v_al.id and i.libro_id = v_ej.libro_id and i.tipo = 'solicitud' and i.ejemplar_id is null
    and i.estado in ('pendiente', 'no_asignado')
  order by c.created_at desc limit 1;

  if v_item is not null then
    update prestamo_items set ejemplar_id = v_ej.id, estado = 'asignado', fecha_asignacion = current_date where id = v_item;
  else
    insert into prestamo_items (alumno_id, socio_id, libro_id, tipo, a_mano, ejemplar_id, estado, fecha_asignacion)
    values (v_al.id, v_al.socio_id, v_ej.libro_id, 'solicitud', true, v_ej.id, 'asignado', current_date);
  end if;
  update libros_ejemplares set estado = 'prestado' where id = v_ej.id;
end;
$$;
grant execute on function prestamo_admin_reservar(uuid, uuid) to authenticated;

create or replace function prestamo_admin_quitar_reserva(p_item_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_item prestamo_items;
begin
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La reserva no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: registra antes su devolución.'; end if;
  if v_item.ejemplar_id is not null then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  if v_item.a_mano then
    delete from prestamo_items where id = p_item_id;
  else
    update prestamo_items set ejemplar_id = null, estado = 'no_asignado', fecha_asignacion = null where id = p_item_id;
  end if;
end;
$$;
grant execute on function prestamo_admin_quitar_reserva(uuid) to authenticated;


-- ==================================================================
-- EVENTOS: SOLO FAMILIAS CON LOS DATOS CONFIRMADOS
--  · Nadie de una familia sin los datos confirmados puede participar en
--    un evento: ni apuntándose ella ni apuntada por la Junta (plazas
--    reservadas, «Apuntar» desde el panel). Antes la Junta podía saltarse
--    esta regla.
--  · Lo mismo para postularse (o ser asignado) a un puesto de la Cabalgata.
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
  v_nac date;
  v_edad integer;
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    if new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- La familia tiene que tener los datos confirmados (etapa, curso y aula): también
  -- cuando apunta la Junta (plazas reservadas, «Apuntar» desde el panel)
  if new.tipo_miembro in ('adulto', 'alumno') and new.socio_id is not null
     and (select datos_revisados_en from socios where id = new.socio_id) is null then
    if es_admin then
      raise exception 'Esta familia no tiene los datos confirmados: no puede participar en eventos hasta que los confirme (Listados → Datos sin confirmar).';
    end if;
    raise exception 'Antes de apuntaros a eventos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  -- Eventos por edad (p. ej. la Cabalgata): edad el día del evento
  if new.tipo_miembro = 'alumno' and not new.es_voluntario and new.actividad_id is null and ev.elegibilidad_modo = 'edad' then
    select fecha_nacimiento into v_nac from alumnos where id = new.alumno_id;
    if v_nac is null then
      raise exception 'Falta la fecha de nacimiento de este alumno o alumna: añadidla en Mis datos.';
    end if;
    v_edad := date_part('year', age(coalesce(ev.fecha::date, current_date), v_nac));
    if (ev.edad_min is not null and v_edad < ev.edad_min) or (ev.edad_max is not null and v_edad > ev.edad_max) then
      raise exception 'Este evento es para alumnos de % a % años.', coalesce(ev.edad_min, 0), coalesce(ev.edad_max, 99);
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario;
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto'   -- vale si el adulto va al evento o es voluntario/a
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;

create or replace function evento_postulaciones_reglas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  e eventos;
  v_admin boolean := coalesce(is_admin(), false);
  v_elegidos integer;
  v_max integer;
begin
  if tg_op = 'DELETE' then
    if not v_admin then
      select * into e from eventos where id = old.evento_id;
      if old.estado = 'elegido' then
        raise exception 'Ya tiene el puesto de %. Si no podéis, escribid a la Junta.', _nombre_puesto(old.puesto);
      end if;
      if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
      if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
        raise exception 'El plazo para postularse ya ha terminado.';
      end if;
    end if;
    return old;
  end if;

  select * into e from eventos where id = new.evento_id;
  if not found then raise exception 'Evento no encontrado.'; end if;
  if not (new.puesto = any (coalesce(e.puestos, '{}'))) then
    raise exception 'En este evento no se puede postular a %.', _nombre_puesto(new.puesto);
  end if;
  if not exists (select 1 from adultos where id = new.adulto_id and socio_id = new.socio_id) then
    raise exception 'Ese adulto no es de la familia.';
  end if;
  if (select datos_revisados_en from socios where id = new.socio_id) is null then
    if v_admin then
      raise exception 'Esta familia no tiene los datos confirmados: no puede participar en eventos hasta que los confirme (Listados → Datos sin confirmar).';
    end if;
    raise exception 'Antes de postularos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  if tg_op = 'INSERT' and not v_admin then
    if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
    if e.fecha_apertura_socios is not null and e.fecha_apertura_socios > now() then
      raise exception 'Todavía no se puede postular: la inscripción no está abierta.';
    end if;
    if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
      raise exception 'El plazo para postularse ya ha terminado.';
    end if;
  end if;

  if exists (select 1 from evento_postulaciones p where p.evento_id = new.evento_id and p.adulto_id = new.adulto_id and p.id <> new.id) then
    raise exception 'Cada persona puede postularse a un solo puesto.';
  end if;
  if _acompana_alumno(new.evento_id, new.adulto_id) then
    raise exception 'Va como acompañante de un alumno/a: no puede postularse a ningún puesto.';
  end if;

  if new.estado = 'elegido' and (tg_op = 'INSERT' or old.estado is distinct from 'elegido' or old.puesto is distinct from new.puesto) then
    -- Antes del sorteo, a mano solo los pajes reservados; después, todas las plazas del puesto
    v_max := case when e.sorteo_realizado then (case when new.puesto = 'paje' then 2 else 1 end)
                  when new.puesto = 'paje' then e.pajes_reservados else 0 end;
    select count(*) into v_elegidos from evento_postulaciones
    where evento_id = new.evento_id and puesto = new.puesto and estado = 'elegido' and id <> new.id;
    if v_elegidos >= v_max then
      if not e.sorteo_realizado and v_max = 0 then
        raise exception '% se sortea: no se puede asignar a mano antes del sorteo.', _nombre_puesto(new.puesto);
      end if;
      raise exception 'Ya están asignadas todas las plazas de %.', _nombre_puesto(new.puesto);
    end if;
  end if;
  return new;
end;
$$;

-- ==================================================================
-- DOCUMENTOS DE UN ALUMNO CON SU ADULTO (CABALGATA)
--  · documentos_evento.aplica_a admite 'pareja': un documento por cada
--    alumno/a apuntado con el adulto que le acompaña (p. ej. la
--    autorización de menores de la Cabalgata). Lleva los datos del
--    alumno/a, de su acompañante (socio o no) y de quien firma.
--  · Al apuntar a un alumno/a con su adulto se guarda el parentesco del
--    adulto (evento_inscripciones.parentesco) y, si no es socio, su móvil
--    (movil_invitado): los dos salen en la autorización.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table documentos_evento drop constraint if exists documentos_evento_aplica_a_check;
alter table documentos_evento add constraint documentos_evento_aplica_a_check
  check (aplica_a in ('adulto', 'alumno', 'pareja'));

alter table evento_inscripciones add column if not exists parentesco text;
alter table evento_inscripciones add column if not exists movil_invitado text;


-- ==================================================================
-- EVENTOS DE PRUEBA (SOLO LOS VE LA JUNTA Y LAS CUENTAS DE PRUEBA)
--  · eventos.solo_pruebas: el evento existe en la base de datos real pero
--    solo lo ven la Junta y las cuentas de prueba (las que llevan
--    «ampa-prueba-» en el email, que crean y borran los scripts de
--    pruebas). Las familias reales no lo ven en ningún sitio.
--  · Lo usa herramientas\probar-cabalgata.bat para probar la Cabalgata
--    entera en tu ordenador antes de subirla.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists solo_pruebas boolean not null default false;

-- ¿La sesión es de una cuenta de prueba?
create or replace function es_cuenta_de_pruebas()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from adultos where id = auth.uid() and email ilike '%ampa-prueba-%');
$$;
grant execute on function es_cuenta_de_pruebas() to authenticated, anon;

drop policy if exists "todos ven eventos activos" on eventos;
create policy "todos ven eventos activos" on eventos for select
  using ((activo = true and (not solo_pruebas or es_cuenta_de_pruebas())) or is_admin());

-- Y nadie que no sea de prueba se puede apuntar a uno (aunque supiera su id)
create or replace function eventos_solo_pruebas_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from eventos where id = new.evento_id and solo_pruebas)
     and auth.uid() is not null and not coalesce(is_admin(), false) and not es_cuenta_de_pruebas() then
    raise exception 'Este evento no está disponible.';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_solo_pruebas_inscripcion on evento_inscripciones;
create trigger trg_eventos_solo_pruebas_inscripcion before insert on evento_inscripciones
  for each row execute function eventos_solo_pruebas_inscripcion();



-- ==================================================================
-- EVENTOS DE PRUEBA: TAMBIÉN PARA UNA FAMILIA REAL QUE PRUEBA
--  · pruebas_familias: familias reales que, mientras dura una prueba,
--    ven los eventos de prueba (solo_pruebas) y se pueden apuntar, como
--    las cuentas de prueba. Las añade y las quita herramientas\probar-cabalgata.bat
--    (solo la clave secreta puede tocar esta tabla).
-- Requiere migracion-eventos-prueba.sql. Se puede ejecutar varias veces.
-- ==================================================================

create table if not exists pruebas_familias (
  socio_id uuid primary key references socios(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table pruebas_familias enable row level security;   -- sin políticas: solo la clave secreta
-- La clave secreta (los scripts de prueba) tiene que poder leerla y escribirla
grant select, insert, update, delete on pruebas_familias to service_role;

create or replace function es_cuenta_de_pruebas()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from adultos where id = auth.uid() and email ilike '%ampa-prueba-%')
      or exists (select 1 from pruebas_familias where socio_id = mi_socio_id());
$$;


-- ==================================================================
-- INSCRIPCIÓN COMPLETA = DOCUMENTOS FIRMADOS
--  · En un evento con documentos para firmar (p. ej. la Cabalgata: la
--    autorización de menores y el cordón de seguridad), una inscripción
--    (un alumno/a con su adulto, o una persona sola) solo está completa
--    cuando están firmados todos los documentos que le tocan.
--  · Solo entran en el sorteo las inscripciones completas.
--  · evento_inscripciones_incompletas(evento): las inscripciones que no
--    están completas y qué les falta (la Junta ve todas; cada familia, las
--    suyas; la función del sorteo, todas).
--  · mis_inscripciones_incompletas(): para el aviso a la familia cada vez
--    que entra en la web.
--  · La Junta puede avisarles (email y aviso en el móvil) desde el panel:
--    avisos_enviados evita repetir un email si se corta el envío, y el
--    historial (difusiones) lo apunta con el canal 'incompletas'.
-- Un documento le toca a una persona igual que en la página de Eventos:
--   adulto → cada adulto apuntado (socio o no socio)
--   alumno y pareja → cada alumno/a apuntado (si el documento es solo para
--   ciertos cursos o edades, solo a quien los cumple)
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function _documento_le_toca(d documentos_evento, i evento_inscripciones)
returns boolean language sql stable security definer set search_path = public as $$
  select case
    when d.aplica_a = 'adulto' then i.tipo_miembro in ('adulto', 'invitado')
    when d.aplica_a in ('alumno', 'pareja') then i.tipo_miembro = 'alumno' and (
      d.elegibilidad_modo is null
      or (d.elegibilidad_modo = 'curso' and (
            jsonb_typeof(d.cursos_permitidos) is distinct from 'array' or jsonb_array_length(d.cursos_permitidos) = 0
            or exists (select 1 from alumnos al, jsonb_array_elements(d.cursos_permitidos) c
                       where al.id = i.alumno_id and c->>'etapa' = al.etapa and c->>'curso' = al.curso)))
      or (d.elegibilidad_modo = 'edad' and exists (
            select 1 from alumnos al where al.id = i.alumno_id and al.fecha_nacimiento is not null
              and (d.edad_min is null or _edad_en(al.fecha_nacimiento, current_date) >= d.edad_min)
              and (d.edad_max is null or _edad_en(al.fecha_nacimiento, current_date) <= d.edad_max))))
    else false end;
$$;
revoke all on function _documento_le_toca(documentos_evento, evento_inscripciones) from public, anon, authenticated;

create or replace function _documento_firmado(d documentos_evento, i evento_inscripciones)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from documentos_evento_respuestas r
    where r.documento_evento_id = d.id
      and ((i.tipo_miembro = 'adulto' and r.adulto_id = i.adulto_id)
        or (i.tipo_miembro = 'invitado' and r.evento_inscripcion_id = i.id)
        or (i.tipo_miembro = 'alumno' and r.alumno_id = i.alumno_id)));
$$;
revoke all on function _documento_firmado(documentos_evento, evento_inscripciones) from public, anon, authenticated;

create or replace function _nombre_inscrito(i evento_inscripciones)
returns text language sql stable security definer set search_path = public as $$
  select case i.tipo_miembro
    when 'alumno' then (select al.nombre || ' ' || al.apellidos from alumnos al where al.id = i.alumno_id)
    when 'adulto' then (select a.nombre || ' ' || a.apellidos from adultos a where a.id = i.adulto_id)
    else coalesce(i.nombre_invitado, '') || ' ' || coalesce(i.apellidos_invitado, '') end;
$$;
revoke all on function _nombre_inscrito(evento_inscripciones) from public, anon, authenticated;

-- grupo: la pareja (grupo_id) o la persona sola (id de su inscripción)
drop function if exists evento_inscripciones_incompletas(uuid);
create function evento_inscripciones_incompletas(p_evento uuid)
returns table (grupo uuid, socio_id uuid, faltan text[])
language sql stable security definer set search_path = public as $$
  select coalesce(i.grupo_id, i.id), i.socio_id,
         array_agg(distinct d.titulo || ' de ' || btrim(_nombre_inscrito(i)))
  from evento_inscripciones i
  join documentos_evento d on d.evento_id = i.evento_id
  where i.evento_id = p_evento and i.actividad_id is null and not i.es_voluntario
    and (auth.uid() is null or coalesce(is_admin(), false) or i.socio_id = mi_socio_id())
    and _documento_le_toca(d, i) and not _documento_firmado(d, i)
  group by 1, 2;
$$;
grant execute on function evento_inscripciones_incompletas(uuid) to authenticated;

-- La familia: eventos que aún no han pasado con alguna inscripción sin terminar
drop function if exists mis_inscripciones_incompletas();
create function mis_inscripciones_incompletas()
returns table (evento_id uuid, titulo text, fecha timestamptz, por_sorteo boolean, sorteo_realizado boolean, cierre timestamptz, faltan text[])
language sql stable security definer set search_path = public as $$
  select e.id, e.titulo, e.fecha, e.metodo_asignacion = 'sorteo', e.sorteo_realizado, e.fecha_cierre_inscripcion,
         array_agg(distinct d.titulo || ' de ' || btrim(_nombre_inscrito(i)))
  from evento_inscripciones i
  join eventos e on e.id = i.evento_id
  join documentos_evento d on d.evento_id = i.evento_id
  where i.socio_id = mi_socio_id() and i.actividad_id is null and not i.es_voluntario
    and i.estado <> 'no_ganador' and (not e.sorteo_realizado or i.estado = 'ganador')
    and (e.fecha is null or e.fecha >= now())
    and _documento_le_toca(d, i) and not _documento_firmado(d, i)
  group by e.id, e.titulo, e.fecha, e.metodo_asignacion, e.sorteo_realizado, e.fecha_cierre_inscripcion;
$$;
grant execute on function mis_inscripciones_incompletas() to authenticated;

-- Emails ya enviados en un envío por tandas (si se repite una tanda, no se reenvía)
create table if not exists avisos_enviados (
  envio_id uuid not null,
  ref_id uuid,
  socio_id uuid not null references socios(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (envio_id, socio_id)
);
alter table avisos_enviados enable row level security;   -- sin políticas: solo las funciones de Netlify
grant select, insert, update, delete on avisos_enviados to service_role;

alter table difusiones drop constraint if exists difusiones_canal_check;
alter table difusiones add constraint difusiones_canal_check check (canal in ('aviso', 'circular', 'recogida', 'incompletas'));



-- ==================================================================
-- CABALGATA: LA JUNTA ASIGNA PLAZAS A MANO DESPUÉS DEL SORTEO
--  · Después del sorteo la Junta puede dar una plaza a una pareja que no
--    salió (o que no entró por no tener los documentos firmados) y quitarla
--    a otra. Nunca más alumnos/as con plaza que el aforo del evento.
--  · Los puestos (Responsable, Reyes, Pajes) ya se podían cambiar después
--    del sorteo; ahora también se pueden dar a un adulto socio que no se
--    había postulado (lo hace la pantalla, la base de datos ya lo admitía).
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function evento_inscripciones_reservadas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_admin boolean := auth.uid() is null or coalesce(is_admin(), false);
  v_reservadas integer;
  v_usadas integer;
  e eventos;
begin
  if tg_op = 'DELETE' then
    if not v_admin and old.asignada_a_mano then
      raise exception 'Esta plaza os la ha dado la Junta. Si no podéis ir, escribid a la Junta.';
    end if;
    return old;
  end if;
  if not v_admin then
    if tg_op = 'INSERT' and (new.estado <> 'pendiente' or new.asignada_a_mano or new.creada_por_junta) then
      raise exception 'Esta inscripción no se puede hacer así.';
    end if;
    if tg_op = 'UPDATE' and (new.asignada_a_mano is distinct from old.asignada_a_mano or new.creada_por_junta is distinct from old.creada_por_junta) then
      raise exception 'Esta inscripción no se puede cambiar.';
    end if;
    return new;
  end if;
  if new.asignada_a_mano and new.tipo_miembro = 'alumno' and new.actividad_id is null and not new.es_voluntario
     and (tg_op = 'INSERT' or not old.asignada_a_mano) then
    select plazas_reservadas into v_reservadas from eventos where id = new.evento_id;
    select count(*) into v_usadas from evento_inscripciones
    where evento_id = new.evento_id and asignada_a_mano and tipo_miembro = 'alumno' and actividad_id is null and id <> new.id;
    if v_usadas >= coalesce(v_reservadas, 0) then
      raise exception 'Ya están asignadas todas las plazas reservadas (%).', coalesce(v_reservadas, 0);
    end if;
  end if;
  -- Después del sorteo la Junta puede dar y quitar plazas a mano, pero sin pasar del aforo
  if new.estado = 'ganador' and new.tipo_miembro = 'alumno' and new.actividad_id is null and not new.es_voluntario
     and (tg_op = 'INSERT' or old.estado is distinct from 'ganador') then
    select * into e from eventos where id = new.evento_id;
    if e.requiere_pareja_adulto_alumno and e.aforo_total is not null then
      select count(*) into v_usadas from evento_inscripciones
      where evento_id = new.evento_id and estado = 'ganador' and tipo_miembro = 'alumno'
        and actividad_id is null and not es_voluntario and id <> new.id;
      if v_usadas >= e.aforo_total then
        raise exception 'Ya están ocupadas todas las plazas (%). Quita antes una plaza a otra pareja.', e.aforo_total;
      end if;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_inscripciones_reservadas on evento_inscripciones;
create trigger trg_evento_inscripciones_reservadas before insert or update or delete on evento_inscripciones
  for each row execute function evento_inscripciones_reservadas();


-- ==================================================================
-- MOCHILA JUGONA EXPLORADORA: HORARIO EDITABLE
--  · La hora de recogida y la de devolución (los viernes) se guardan en
--    mochila_config y la Junta las cambia en Panel → Mochila Jugona
--    Exploradora. Las ven la web (Inicio, la página de la Mochila y el
--    panel) y el email que avisa del turno.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table mochila_config add column if not exists recogida_desde time not null default '17:30';
alter table mochila_config add column if not exists recogida_hasta time not null default '18:00';
alter table mochila_config add column if not exists devolucion_desde time not null default '16:00';
alter table mochila_config add column if not exists devolucion_hasta time not null default '16:30';
alter table mochila_config drop constraint if exists mochila_config_horario_check;
alter table mochila_config add constraint mochila_config_horario_check
  check (recogida_desde < recogida_hasta and devolucion_desde < devolucion_hasta);
insert into mochila_config (id) values (1) on conflict (id) do nothing;
grant select on mochila_config to anon, authenticated;
grant update on mochila_config to authenticated;


-- ==================================================================
-- BANCO DE UNIFORMES: EMAIL A QUIEN NO HA RECOGIDO SUS PRENDAS
--  · Panel → Banco de Uniformes, con los resultados publicados: el email
--    de recogida se puede mandar solo a las familias que tienen prendas
--    asignadas sin recoger (ni devueltas al stock), con solo esas prendas.
--  · Queda en el historial de difusiones con su propio canal: sin_recoger.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table difusiones drop constraint if exists difusiones_canal_check;
alter table difusiones add constraint difusiones_canal_check check (canal in ('aviso', 'circular', 'recogida', 'incompletas', 'sin_recoger'));


-- ==================================================================
-- MOCHILA JUGONA EXPLORADORA: SOLO FAMILIAS CON LOS DATOS CONFIRMADOS
--  · Una familia solo puede apuntarse a la lista de espera si ha
--    confirmado sus datos (Mis datos), igual que en los eventos.
--  · La Junta (Panel) puede seguir apuntando a quien haga falta.
--  · No toca a las familias que ya están en la lista.
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function mochila_cola_datos_confirmados()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- La Junta y el servidor (sin sesión de usuario) no tienen esta limitación
  if auth.uid() is null or coalesce(is_admin(), false) then return new; end if;
  if new.tipo = 'socio' and (select datos_revisados_en from socios where id = new.socio_id) is null then
    raise exception 'Antes de apuntaros a la Mochila Jugona Exploradora, confirmad los datos de vuestra familia en Mis datos.';
  end if;
  return new;
end;
$$;
revoke execute on function mochila_cola_datos_confirmados() from public, anon, authenticated;

drop trigger if exists mochila_cola_datos_confirmados on mochila_cola;
create trigger mochila_cola_datos_confirmados before insert on mochila_cola
  for each row execute function mochila_cola_datos_confirmados();


-- ==================================================================
-- EVENTOS: «MÁS INFORMACIÓN» Y PLAZAS POR PAREJAS
--  · evento_info: bloques de información de un evento, aparte de la
--    descripción (p. ej. la obra de teatro de la Chocolatada): título,
--    texto, una imagen y un enlace. Los ve cualquiera (también la página
--    de no socios); los gestiona la Junta en Panel → Eventos → Más información.
--    Las imágenes van al bucket público «carrusel» (carpeta info/).
--  · En los eventos por parejas (Cabalgata) las plazas son de alumnos/as:
--    cada pareja alumno/a-adulto ocupa una plaza. evento_plazas_disponibles
--    y el control de aforo cuentan solo los alumnos/as (sin los que se
--    quedaron sin plaza en el sorteo).
-- Se puede ejecutar varias veces.
-- ==================================================================

create table if not exists evento_info (
  id uuid primary key default gen_random_uuid(),
  evento_id uuid not null references eventos(id) on delete cascade,
  orden integer not null default 0,
  titulo text,
  texto text,
  imagen_url text,
  enlace_url text,
  enlace_texto text,
  created_at timestamptz not null default now(),
  constraint evento_info_enlace_check check (enlace_url is null or enlace_url ~* '^https?://'),
  constraint evento_info_contenido_check check (num_nonnulls(nullif(btrim(titulo), ''), nullif(btrim(texto), ''), imagen_url, enlace_url) > 0)
);
create index if not exists evento_info_evento_idx on evento_info (evento_id, orden);
alter table evento_info enable row level security;
drop policy if exists "todos ven la informacion de los eventos" on evento_info;
create policy "todos ven la informacion de los eventos" on evento_info for select using (true);
drop policy if exists "admins gestionan la informacion de los eventos" on evento_info;
create policy "admins gestionan la informacion de los eventos" on evento_info for all
  using (is_admin()) with check (is_admin());
grant select on evento_info to anon, authenticated;
grant insert, update, delete on evento_info to authenticated;

create or replace function evento_plazas_disponibles(p_evento_id uuid)
returns integer language sql security definer set search_path = public stable as $$
  select case when e.aforo_total is null then null
    else e.aforo_total - (select count(*) from evento_inscripciones i
      where i.evento_id = p_evento_id and i.actividad_id is null and not i.es_voluntario
        -- por parejas: cada plaza es un alumno/a (con su adulto)
        and (not e.requiere_pareja_adulto_alumno or (i.tipo_miembro = 'alumno' and i.estado <> 'no_ganador')))::integer
  end
  from eventos e where e.id = p_evento_id;
$$;
grant execute on function evento_plazas_disponibles(uuid) to authenticated, anon;

create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
  v_nac date;
  v_edad integer;
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    if new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- La familia tiene que tener los datos confirmados (etapa, curso y aula): también
  -- cuando apunta la Junta (plazas reservadas, «Apuntar» desde el panel)
  if new.tipo_miembro in ('adulto', 'alumno') and new.socio_id is not null
     and (select datos_revisados_en from socios where id = new.socio_id) is null then
    if es_admin then
      raise exception 'Esta familia no tiene los datos confirmados: no puede participar en eventos hasta que los confirme (Listados → Datos sin confirmar).';
    end if;
    raise exception 'Antes de apuntaros a eventos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  -- Eventos por edad (p. ej. la Cabalgata): edad el día del evento
  if new.tipo_miembro = 'alumno' and not new.es_voluntario and new.actividad_id is null and ev.elegibilidad_modo = 'edad' then
    select fecha_nacimiento into v_nac from alumnos where id = new.alumno_id;
    if v_nac is null then
      raise exception 'Falta la fecha de nacimiento de este alumno o alumna: añadidla en Mis datos.';
    end if;
    v_edad := date_part('year', age(coalesce(ev.fecha::date, current_date), v_nac));
    if (ev.edad_min is not null and v_edad < ev.edad_min) or (ev.edad_max is not null and v_edad > ev.edad_max) then
      raise exception 'Este evento es para alumnos de % a % años.', coalesce(ev.edad_min, 0), coalesce(ev.edad_max, 99);
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  -- (por parejas, como la Cabalgata: cada plaza es un alumno/a con su adulto, y solo cuentan los alumnos/as)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null
     and (not ev.requiere_pareja_adulto_alumno or new.tipo_miembro = 'alumno') then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario
        and (not ev.requiere_pareja_adulto_alumno or (tipo_miembro = 'alumno' and estado <> 'no_ganador'));
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto'   -- vale si el adulto va al evento o es voluntario/a
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;


-- ==================================================================
-- DOCUMENTOS DE PAREJA (CABALGATA) LIGADOS A LA INSCRIPCIÓN
--  · El documento firmado de un alumno/a con su acompañante va ligado a
--    esa inscripción (evento_inscripcion_id). Si se desapuntan y se
--    vuelven a apuntar (con el mismo acompañante o con otro), el anterior
--    se descarta y hay que firmarlo de nuevo con los datos de ese momento.
--    Antes seguía valiendo el firmado la primera vez.
--  · Los ya firmados se ligan a la inscripción actual del alumno/a.
-- Requiere migracion-inscripcion-completa.sql. Se puede ejecutar varias veces.
-- ==================================================================

update documentos_evento_respuestas r
set evento_inscripcion_id = (
  select i.id from evento_inscripciones i
  where i.evento_id = d.evento_id and i.alumno_id = r.alumno_id and i.tipo_miembro = 'alumno' and i.actividad_id is null
    and i.created_at <= r.created_at   -- firmado después de apuntarse; si se volvieron a apuntar después, no vale
  order by i.created_at desc limit 1)
from documentos_evento d
where d.id = r.documento_evento_id and d.aplica_a = 'pareja'
  and r.alumno_id is not null and r.evento_inscripcion_id is null;

-- Los firmados de pareja cuya inscripción ya no existe (se desapuntaron) se descartan
delete from documentos_evento_respuestas r
using documentos_evento d
where d.id = r.documento_evento_id and d.aplica_a = 'pareja' and r.evento_inscripcion_id is null;

create or replace function _documento_firmado(d documentos_evento, i evento_inscripciones)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from documentos_evento_respuestas r
    where r.documento_evento_id = d.id
      and ((i.tipo_miembro = 'adulto' and r.adulto_id = i.adulto_id)
        or (i.tipo_miembro = 'invitado' and r.evento_inscripcion_id = i.id)
        -- pareja (Cabalgata): el documento es de esa inscripción (alumno/a con ese acompañante)
        or (i.tipo_miembro = 'alumno' and d.aplica_a = 'pareja' and r.evento_inscripcion_id = i.id)
        or (i.tipo_miembro = 'alumno' and d.aplica_a <> 'pareja' and r.alumno_id = i.alumno_id)));
$$;
revoke all on function _documento_firmado(documentos_evento, evento_inscripciones) from public, anon, authenticated;


-- ==================================================================
-- DOS TIPOS DE ADMIN: SUPERADMIN (CUENTA PRINCIPAL, SOCIO 0000) Y JUNTA
--  Solo el superadmin puede (la Junta no, aunque lo intente desde fuera
--  de la web; el servidor y las tareas automáticas no tienen límite):
--  · Modificar datos de otras familias: socios, adultos y alumnos/as
--    (la Junta sí puede marcar la matrícula de un alumno/a como verificada),
--    y «Confirmar por la familia».
--  · Eventos: apuntar o desapuntar a otras familias, dar o quitar plazas y
--    puestos a mano, marcar un evento como sorteado y borrar eventos
--    (menos las fechas de venta de lotería).
--  · Banco de Libros y Banco de Uniformes: cerrar, cancelar o publicar una
--    convocatoria, anular el reparto, asignar o quitar a mano, quitar una
--    reserva de libro y borrar el pedido de una familia.
--  · Datos del acreedor SEPA, borrar donaciones y anular el comienzo de una
--    campaña de lotería.
--  (Hacer el sorteo, el reparto, gestionar cuentas e importar socios se
--  comprueba en las funciones de Netlify.)
--  Para las pruebas automáticas: superadmins_prueba (solo cuentas de prueba).
-- Se puede ejecutar varias veces.
-- ==================================================================

-- Pruebas automáticas: un adulto de prueba (email «ampa-prueba-») puede hacer
-- de superadmin si está en esta tabla. Solo el servidor puede escribirla;
-- la Junta no puede apuntarse.
create table if not exists superadmins_prueba (
  adulto_id uuid primary key references adultos(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table superadmins_prueba enable row level security;
revoke all on superadmins_prueba from anon, authenticated;
grant select, insert, delete on superadmins_prueba to service_role;

create or replace function es_admin_principal() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from adultos a join socios s on s.id = a.socio_id
                  where a.id = auth.uid() and a.role = 'admin' and s.numero_secuencial = '0000')
      or exists (select 1 from superadmins_prueba p join adultos a on a.id = p.adulto_id
                  where a.id = auth.uid() and a.role = 'admin' and a.email ilike '%ampa-prueba-%');
$$;
grant execute on function es_admin_principal() to authenticated;

-- Sin sesión de usuario (servidor, tareas automáticas) no hay límite
create or replace function _exigir_superadmin(p_que text) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is not null and not es_admin_principal() then
    raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede %.', p_que;
  end if;
end;
$$;
revoke all on function _exigir_superadmin(text) from public, anon;
grant execute on function _exigir_superadmin(text) to authenticated;

-- Un admin de la Junta tocando datos de otra familia (no la suya)
create or replace function _junta_en_otra_familia(p_socio uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and coalesce(is_admin(), false) and not es_admin_principal()
     and p_socio is distinct from mi_socio_id();
$$;
revoke all on function _junta_en_otra_familia(uuid) from public, anon, authenticated;

-- Datos de las familias
create or replace function solo_superadmin_datos_familia() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_fila jsonb := to_jsonb(coalesce(new, old));
  v_socio uuid := (case when tg_table_name = 'socios' then v_fila->>'id' else v_fila->>'socio_id' end)::uuid;
begin
  if not _junta_en_otra_familia(v_socio) then return coalesce(new, old); end if;
  -- La Junta sí puede verificar la matrícula de un alumno/a (solo esa marca)
  if tg_table_name = 'alumnos' and tg_op = 'UPDATE'
     and (to_jsonb(new) - 'verificado' - 'updated_at') = (to_jsonb(old) - 'verificado' - 'updated_at') then
    return new;
  end if;
  raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede modificar los datos de otras familias.';
end;
$$;
drop trigger if exists solo_superadmin_datos_familia on socios;
create trigger solo_superadmin_datos_familia before insert or update or delete on socios
  for each row execute function solo_superadmin_datos_familia();
drop trigger if exists solo_superadmin_datos_familia on adultos;
create trigger solo_superadmin_datos_familia before insert or update or delete on adultos
  for each row execute function solo_superadmin_datos_familia();
drop trigger if exists solo_superadmin_datos_familia on alumnos;
create trigger solo_superadmin_datos_familia before insert or update or delete on alumnos
  for each row execute function solo_superadmin_datos_familia();

-- Inscripciones y puestos de otras familias (apuntar, desapuntar, dar o quitar plazas y puestos)
create or replace function solo_superadmin_inscripciones() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if _junta_en_otra_familia(coalesce(new.socio_id, old.socio_id)) then
    raise exception 'Solo la cuenta principal del AMPA (socio 0000) puede apuntar, desapuntar o asignar plazas y puestos a mano.';
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists solo_superadmin_inscripciones on evento_inscripciones;
create trigger solo_superadmin_inscripciones before insert or update or delete on evento_inscripciones
  for each row execute function solo_superadmin_inscripciones();
drop trigger if exists solo_superadmin_inscripciones on evento_postulaciones;
create trigger solo_superadmin_inscripciones before insert or update or delete on evento_postulaciones
  for each row execute function solo_superadmin_inscripciones();

-- Eventos: borrar (menos las fechas de venta de lotería) y marcar como sorteado
create or replace function solo_superadmin_eventos() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' and old.plantilla is distinct from 'loteria' then
    perform _exigir_superadmin('borrar un evento');
  elsif tg_op = 'UPDATE' and new.sorteo_realizado is distinct from old.sorteo_realizado then
    perform _exigir_superadmin('hacer el sorteo');
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists solo_superadmin_eventos on eventos;
create trigger solo_superadmin_eventos before update or delete on eventos
  for each row execute function solo_superadmin_eventos();

-- Datos del acreedor SEPA
create or replace function solo_superadmin_sepa_config() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform _exigir_superadmin('cambiar los datos del acreedor SEPA');
  return coalesce(new, old);
end;
$$;
drop trigger if exists solo_superadmin_sepa_config on mandato_sepa_config;
create trigger solo_superadmin_sepa_config before insert or update or delete on mandato_sepa_config
  for each row execute function solo_superadmin_sepa_config();

-- Borrar donaciones
create or replace function solo_superadmin_borrar_donacion() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform _exigir_superadmin('borrar una donación');
  return old;
end;
$$;
drop trigger if exists solo_superadmin_borrar_donacion on donaciones;
create trigger solo_superadmin_borrar_donacion before delete on donaciones
  for each row execute function solo_superadmin_borrar_donacion();

-- Lotería: anular el comienzo de una campaña
create or replace function solo_superadmin_loteria_campana() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.inicio is not null and new.inicio is null then
    perform _exigir_superadmin('anular el comienzo de una campaña de lotería');
  end if;
  return new;
end;
$$;
drop trigger if exists solo_superadmin_loteria_campana on loteria_campanas;
create trigger solo_superadmin_loteria_campana before update on loteria_campanas
  for each row execute function solo_superadmin_loteria_campana();

-- Acciones de los repartos y de los datos de las familias (funciones)
create or replace function prestamo_admin_quitar_reserva(p_item_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_item prestamo_items;
begin
  perform _exigir_superadmin('quitar la reserva de un libro');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La reserva no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: registra antes su devolución.'; end if;
  if v_item.ejemplar_id is not null then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  if v_item.a_mano then
    delete from prestamo_items where id = p_item_id;
  else
    update prestamo_items set ejemplar_id = null, estado = 'no_asignado', fecha_asignacion = null where id = p_item_id;
  end if;
end;
$$;

create or replace function prestamo_admin_asignar(p_item_id uuid, p_ejemplar_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_item prestamo_items;
  v_ejemplar libros_ejemplares;
begin
  perform _exigir_superadmin('asignar a mano un libro del reparto');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La solicitud no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: no se puede cambiar.'; end if;

  select * into v_ejemplar from libros_ejemplares where id = p_ejemplar_id;
  if not found then raise exception 'El ejemplar no existe.'; end if;
  if v_ejemplar.libro_id <> v_item.libro_id then raise exception 'Ese ejemplar no es del mismo título que la solicitud.'; end if;
  if v_ejemplar.estado <> 'disponible' and v_item.ejemplar_id is distinct from p_ejemplar_id then
    raise exception 'Ese ejemplar no está disponible.';
  end if;

  if v_item.ejemplar_id is not null and v_item.ejemplar_id <> p_ejemplar_id then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  update libros_ejemplares set estado = 'prestado' where id = p_ejemplar_id;
  update prestamo_items
    set ejemplar_id = p_ejemplar_id, estado = 'asignado', fecha_asignacion = coalesce(fecha_asignacion, current_date)
    where id = p_item_id;
end;
$$;

create or replace function prestamo_admin_quitar(p_item_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_item prestamo_items;
begin
  perform _exigir_superadmin('quitar a mano un libro del reparto');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  select * into v_item from prestamo_items where id = p_item_id;
  if not found then raise exception 'La solicitud no existe.'; end if;
  if v_item.entregado_en is not null then raise exception 'Ese libro ya se entregó a la familia: registra antes su devolución.'; end if;
  if v_item.ejemplar_id is not null then
    update libros_ejemplares set estado = 'disponible' where id = v_item.ejemplar_id;
  end if;
  update prestamo_items set ejemplar_id = null, estado = 'no_asignado', fecha_asignacion = null where id = p_item_id;
end;
$$;

create or replace function prestamo_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _exigir_superadmin('anular el reparto del Banco de Libros');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  if exists (select 1 from prestamo_items where convocatoria_id = p_convocatoria_id and entregado_en is not null) then
    raise exception 'Ya hay libros de esta convocatoria entregados a las familias: el reparto no se puede anular entero.';
  end if;
  update libros_ejemplares set estado = 'disponible'
    where id in (select ejemplar_id from prestamo_items where convocatoria_id = p_convocatoria_id and ejemplar_id is not null);
  update prestamo_items set ejemplar_id = null, estado = 'pendiente', fecha_asignacion = null
    where convocatoria_id = p_convocatoria_id and tipo = 'solicitud';
  update prestamo_convocatorias set estado = 'abierta' where id = p_convocatoria_id;
end;
$$;

create or replace function uniformes_admin_resetear_reparto(p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _exigir_superadmin('anular el reparto del Banco de Uniformes');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  if (select estado from uniformes_convocatorias where id = p_convocatoria_id) <> 'repartida' then
    raise exception 'Esta convocatoria no está repartida.';
  end if;
  update prendas_catalogo p set stock = stock + x.n
    from (select prenda_id, count(*)::int n from uniformes_pedidos
          where convocatoria_id = p_convocatoria_id and estado = 'asignado' group by prenda_id) x
    where p.id = x.prenda_id;
  delete from uniformes_pedidos where convocatoria_id = p_convocatoria_id and prioridad = 0;
  update uniformes_pedidos set estado = 'pendiente' where convocatoria_id = p_convocatoria_id and prioridad in (1, 2, 3);
  update uniformes_convocatorias set estado = 'abierta', resumen_reparto = null where id = p_convocatoria_id;
end;
$$;

create or replace function uniformes_admin_asignar(p_alumno_id uuid, p_convocatoria_id uuid, p_prenda_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_socio_id uuid;
  v_actual uniformes_pedidos;
  v_stock integer;
begin
  perform _exigir_superadmin('asignar a mano una prenda del reparto');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);

  select socio_id into v_socio_id from alumnos where id = p_alumno_id;
  if v_socio_id is null then raise exception 'El alumno no existe.'; end if;

  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';
  if found and v_actual.prenda_id = p_prenda_id then return; end if;

  select stock into v_stock from prendas_catalogo where id = p_prenda_id for update;
  if v_stock is null or v_stock < 1 then raise exception 'Esa prenda no tiene stock disponible.'; end if;

  if v_actual.id is not null then
    update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;
    if v_actual.prioridad = 0 then
      delete from uniformes_pedidos where id = v_actual.id;
    else
      update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
    end if;
  end if;

  update prendas_catalogo set stock = stock - 1 where id = p_prenda_id;
  insert into uniformes_pedidos (convocatoria_id, socio_id, alumno_id, prioridad, prenda_id, estado)
  values (p_convocatoria_id, v_socio_id, p_alumno_id, 0, p_prenda_id, 'asignado')
  on conflict (alumno_id, convocatoria_id, prioridad)
  do update set prenda_id = excluded.prenda_id, estado = 'asignado';
end;
$$;

create or replace function uniformes_admin_quitar(p_alumno_id uuid, p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare v_actual uniformes_pedidos;
begin
  perform _exigir_superadmin('quitar a mano una prenda del reparto');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  select * into v_actual from uniformes_pedidos
    where alumno_id = p_alumno_id and convocatoria_id = p_convocatoria_id and estado = 'asignado';
  if not found then raise exception 'Este alumno no tiene ninguna prenda asignada.'; end if;
  update prendas_catalogo set stock = stock + 1 where id = v_actual.prenda_id;
  if v_actual.prioridad = 0 then
    delete from uniformes_pedidos where id = v_actual.id;
  else
    update uniformes_pedidos set estado = 'no_asignado' where id = v_actual.id;
  end if;
end;
$$;

create or replace function uniformes_admin_borrar_pedido(p_socio_id uuid, p_convocatoria_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _exigir_superadmin('borrar el pedido de una familia');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  perform _uniformes_comprobar_editable(p_convocatoria_id);
  update prendas_catalogo p set stock = stock + x.n
    from (select prenda_id, count(*)::int n from uniformes_pedidos
          where convocatoria_id = p_convocatoria_id and socio_id = p_socio_id and estado = 'asignado' group by prenda_id) x
    where p.id = x.prenda_id;
  delete from uniformes_pedidos where convocatoria_id = p_convocatoria_id and socio_id = p_socio_id;
end;
$$;

create or replace function convocatoria_admin_accion(p_tipo text, p_convocatoria_id uuid, p_accion text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_tabla text;
  v_estado text;
  v_nombre text;
begin
  perform _exigir_superadmin('cerrar, cancelar o publicar una convocatoria');
  if not is_admin() then raise exception 'Solo un admin puede hacer esto.'; end if;
  if p_tipo = 'prestamo' then v_tabla := 'prestamo_convocatorias';
  elsif p_tipo = 'uniformes' then v_tabla := 'uniformes_convocatorias';
  else raise exception 'Tipo de convocatoria no válido.'; end if;

  execute format('select estado from %I where id = $1', v_tabla) into v_estado using p_convocatoria_id;
  if v_estado is null then raise exception 'La convocatoria no existe.'; end if;

  if p_accion = 'cerrar' then
    if v_estado <> 'abierta' then raise exception 'Solo se puede cerrar el plazo de una convocatoria abierta.'; end if;
    execute format('update %I set fecha_cierre = now() where id = $1', v_tabla) using p_convocatoria_id;
  elsif p_accion = 'cancelar' then
    if v_estado <> 'abierta' then raise exception 'Solo se puede cancelar una convocatoria que todavía no se ha repartido.'; end if;
    execute format('update %I set estado = ''cancelada'' where id = $1', v_tabla) using p_convocatoria_id;
  elsif p_accion = 'finalizar' and p_tipo = 'uniformes' then
    if v_estado <> 'repartida' then raise exception 'Solo se puede cerrar y guardar una convocatoria ya repartida.'; end if;
    select nombre || ' ' || apellidos into v_nombre from adultos where id = auth.uid();
    update uniformes_convocatorias set estado = 'finalizada', finalizada_en = now(), finalizada_por = v_nombre
      where id = p_convocatoria_id;
  else
    raise exception 'Acción no reconocida.';
  end if;
end;
$$;

create or replace function junta_confirmar_datos(p_socio uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_faltan text;
begin
  perform _exigir_superadmin('confirmar los datos de una familia');
  if not coalesce(is_admin(), false) then raise exception 'Solo la Junta puede hacer esto.'; end if;
  v_faltan := _faltan_datos_familia(p_socio);
  if v_faltan is not null then
    return 'No se puede confirmar: falta la etapa, el curso o el aula de ' || v_faltan || '. Completadlo antes en la ficha de la familia.';
  end if;
  perform set_config('ampa.confirmando_datos', 'si', true);
  update socios set datos_revisados_en = now() where id = p_socio;
  perform set_config('ampa.confirmando_datos', '', true);
  insert into datos_confirmacion_intentos (socio_id, adulto_id, ok, por_la_junta) values (p_socio, auth.uid(), true, true);
  return null;
end;
$$;



-- ==================================================================
-- MOCHILA JUGONA EXPLORADORA: EDITAR LA LISTA, SOLO EL SUPERADMIN
--  · Cambiar el orden de la lista de espera o quitar familias solo lo puede
--    hacer la cuenta principal del AMPA (socio 0000). La Junta sigue
--    asignando, entregando y recibiendo la mochila.
--  · La Junta ya no puede escribir directamente en mochila_cola (lo hace
--    todo a través de las funciones de la Mochila); sí verla entera.
-- Requiere migracion-superadmin.sql. Se puede ejecutar varias veces.
-- ==================================================================

drop policy if exists "admins gestionan toda la mochila" on mochila_cola;
drop policy if exists "admins ven toda la mochila" on mochila_cola;
create policy "admins ven toda la mochila" on mochila_cola for select using (is_admin());
drop policy if exists "superadmin gestiona la mochila" on mochila_cola;
create policy "superadmin gestiona la mochila" on mochila_cola for all
  using (es_admin_principal()) with check (es_admin_principal());

create or replace function mochila_admin_guardar_lista(p_ids uuid[])
returns void language plpgsql security definer set search_path = public as $$
declare v_tiene uuid;
begin
  perform _exigir_superadmin('editar la lista de la Mochila Jugona Exploradora');
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  if exists (select 1 from mochila_cola where estado in ('asignada', 'aceptada')) then
    raise exception 'Hay una familia con el turno asignado: la lista no se puede cambiar hasta que lo rechace o se le entregue la mochila.';
  end if;
  p_ids := coalesce(p_ids, '{}');
  select id into v_tiene from mochila_cola where estado = 'la_tiene';
  if v_tiene is not null and (array_length(p_ids, 1) is null or p_ids[1] <> v_tiene) then
    raise exception 'La familia que tiene la mochila no se puede mover ni quitar: márcala antes como recibida.';
  end if;
  if exists (select 1 from unnest(p_ids) x where not exists (select 1 from mochila_cola c where c.id = x)) then
    raise exception 'La lista ha cambiado mientras la editabas. Recarga la página.';
  end if;
  delete from mochila_cola where not (id = any(p_ids));
  set constraints mochila_cola_posicion_unica deferred;
  update mochila_cola c set posicion = o.n
  from unnest(p_ids) with ordinality as o(id, n) where c.id = o.id;
end;
$$;


-- ==================================================================
-- LOTERÍA: CERRAR (Y REABRIR) UNA CAMPAÑA, SOLO EL SUPERADMIN
--  · Como cerrar las convocatorias del Banco de Libros y del Banco de
--    Uniformes: solo la cuenta principal del AMPA (socio 0000).
--  · Sigue siendo del superadmin anular el comienzo de una campaña.
-- Requiere migracion-superadmin.sql. Se puede ejecutar varias veces.
-- ==================================================================

create or replace function solo_superadmin_loteria_campana() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.inicio is not null and new.inicio is null then
    perform _exigir_superadmin('anular el comienzo de una campaña de lotería');
  end if;
  if new.cerrada_en is distinct from old.cerrada_en then
    perform _exigir_superadmin(case when new.cerrada_en is null then 'reabrir una campaña de lotería' else 'cerrar una campaña de lotería' end);
  end if;
  return new;
end;
$$;


-- ==================================================================
-- EVENTOS A LA MISMA HORA: TAMBIÉN PARA LOS VOLUNTARIOS
--  · Un adulto que es voluntario/a en un evento no puede apuntarse (ni
--    ser voluntario/a) en otro que es a la misma hora, ni al revés.
--  · Los alumnos/as ya no podían estar en dos a la vez, fueran o no
--    voluntarios.
-- Se puede ejecutar varias veces.
-- ==================================================================

create or replace function eventos_validar_incompatibles()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_titulo text; v_nombre text;
begin
  if new.estado = 'no_ganador' then return new; end if;
  if new.alumno_id is not null then
    select e.titulo into v_titulo
    from evento_incompatibles x
    join eventos e on e.id = case when x.evento_a = new.evento_id then x.evento_b else x.evento_a end
    where (x.evento_a = new.evento_id or x.evento_b = new.evento_id)
      and exists (select 1 from evento_inscripciones i
                  where i.evento_id = e.id and i.alumno_id = new.alumno_id
                    and i.estado <> 'no_ganador' and i.id is distinct from new.id)
    limit 1;
    if v_titulo is not null then
      select nombre into v_nombre from alumnos where id = new.alumno_id;
      raise exception '% ya está apuntado/a a «%», que es a la misma hora.', coalesce(v_nombre, 'Este alumno/a'), v_titulo;
    end if;
  elsif new.adulto_id is not null then
    -- Adultos: si es voluntario/a en uno de los dos, no puede estar en el otro
    select e.titulo into v_titulo
    from evento_incompatibles x
    join eventos e on e.id = case when x.evento_a = new.evento_id then x.evento_b else x.evento_a end
    where (x.evento_a = new.evento_id or x.evento_b = new.evento_id)
      and exists (select 1 from evento_inscripciones i
                  where i.evento_id = e.id and i.adulto_id = new.adulto_id
                    and i.estado <> 'no_ganador' and i.id is distinct from new.id
                    and (i.es_voluntario or new.es_voluntario))
    limit 1;
    if v_titulo is not null then
      select nombre into v_nombre from adultos where id = new.adulto_id;
      raise exception '% ya está en «%» (como voluntario/a o apuntado/a), que es a la misma hora.', coalesce(v_nombre, 'Este adulto'), v_titulo;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists trg_eventos_validar_incompatibles on evento_inscripciones;
create trigger trg_eventos_validar_incompatibles before insert or update of alumno_id, adulto_id, evento_id, es_voluntario on evento_inscripciones
  for each row execute function eventos_validar_incompatibles();


-- ==================================================================
-- EVENTOS: MÁS PREGUNTAS PARA CADA ALUMNO/A
--  · Además de la pregunta de siempre (pregunta_extra / pregunta_opciones,
--    que sigue igual), un evento puede tener más: preguntas_extra =
--    [{ "pregunta": "...", "opciones": ["...", "..."] }]. Sin opciones, la
--    respuesta se escribe.
--  · Las respuestas, en el mismo orden: evento_inscripciones.respuestas_extra
--    = ["...", "..."]. También desde la página de no socios.
-- Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists preguntas_extra jsonb not null default '[]'::jsonb;
alter table evento_inscripciones add column if not exists respuestas_extra jsonb not null default '[]'::jsonb;

create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
begin
  select publico_solo_actividades into v_solo from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, tiene_alergias, alergias, respuesta_extra, respuestas_extra,
      instrucciones, sale_solo)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb),
      p_datos->>'instrucciones', (p_datos->>'sale_solo')::boolean)
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, respuesta_extra, respuestas_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb))
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;


-- ==================================================================
-- EVENTOS: CADA PREGUNTA PARA CADA ALUMNO/A, PARA SOCIOS, NO SOCIOS O AMBOS
--  · pregunta_para (la pregunta de siempre): 'todos' | 'socios' | 'no_socios'.
--  · En preguntas_extra, cada pregunta lleva "para" con los mismos valores
--    (sin "para" = todos).
-- Requiere migracion-preguntas-alumno.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists pregunta_para text not null default 'todos';
alter table eventos drop constraint if exists eventos_pregunta_para_check;
alter table eventos add constraint eventos_pregunta_para_check check (pregunta_para in ('todos', 'socios', 'no_socios'));


-- ==================================================================
-- CHARLA ABIERTA PARA ADULTOS (eventos.pregunta_hijos_colegio)
--  · En la página de no socios se pregunta si tienen hijos/as en el
--    colegio y si son socios del AMPA: los socios entran con su cuenta;
--    los demás solo dejan nombre y teléfono (sin email).
--  · Se guarda en evento_inscripciones.tiene_hijos_colegio.
-- Requiere migracion-preguntas-alumno.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists pregunta_hijos_colegio boolean not null default false;
alter table evento_inscripciones add column if not exists tiene_hijos_colegio boolean;
alter table evento_inscripciones drop constraint if exists evento_inscripciones_check;
alter table evento_inscripciones add constraint evento_inscripciones_check check (
  (tipo_miembro = 'adulto' and adulto_id is not null and socio_id is not null) or
  (tipo_miembro = 'alumno' and alumno_id is not null and socio_id is not null) or
  (tipo_miembro = 'invitado' and nombre_invitado is not null and socio_id is not null) or
  -- No socios: nombre y email (en la charla abierta basta el teléfono)
  (tipo_miembro = 'publico' and nombre_contacto is not null and (email_contacto is not null or telefono_contacto is not null))
);

create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
  v_charla boolean;
begin
  select publico_solo_actividades, pregunta_hijos_colegio into v_solo, v_charla from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  -- Charla abierta: basta con el nombre y el teléfono
  if v_charla then
    if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'telefono_contacto'), '') = '' then
      raise exception 'Faltan el nombre y el teléfono.';
    end if;
  elsif coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, tiene_alergias, alergias, respuesta_extra, respuestas_extra,
      instrucciones, sale_solo, tiene_hijos_colegio)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb),
      p_datos->>'instrucciones', (p_datos->>'sale_solo')::boolean, (p_datos->>'tiene_hijos_colegio')::boolean)
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, respuesta_extra, respuestas_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb))
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;

-- Cartel de cada evento (cartelera de eventos.html y publico.html).
-- La imagen va al bucket público «carrusel» (carpeta carteles/).
alter table eventos add column if not exists cartel_url text;

-- Nombre que se pone encima del cartel en la cartelera (si no hay, el título)
alter table eventos add column if not exists cartel_nombre text;

-- Inscripción gratis para no socios según una respuesta: {"pregunta", "respuesta"}
alter table eventos add column if not exists gratis_si jsonb;


-- ==================================================================
-- CHARLA SOLO PARA FAMILIAS DEL COLEGIO (eventos.charla_solo_familias)
--  · En una charla abierta (pregunta_hijos_colegio), si se marca, no se
--    puede apuntar quien dice que no tiene hijos/as en el colegio.
-- Requiere migracion-charla-adultos.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists charla_solo_familias boolean not null default false;

create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
  v_charla boolean;
  v_solo_familias boolean;
begin
  select publico_solo_actividades, pregunta_hijos_colegio, charla_solo_familias into v_solo, v_charla, v_solo_familias from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  -- Charla abierta: basta con el nombre y el teléfono
  if v_charla and v_solo_familias and (p_datos->>'tiene_hijos_colegio')::boolean is not true then
    raise exception 'Esta charla es solo para familias con alumnos o alumnas en el colegio.';
  end if;
  if v_charla then
    if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'telefono_contacto'), '') = '' then
      raise exception 'Faltan el nombre y el teléfono.';
    end if;
  elsif coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, tiene_alergias, alergias, respuesta_extra, respuestas_extra,
      instrucciones, sale_solo, tiene_hijos_colegio)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb),
      p_datos->>'instrucciones', (p_datos->>'sale_solo')::boolean, (p_datos->>'tiene_hijos_colegio')::boolean)
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, edad, respuesta_extra, respuestas_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso',
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb))
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;


-- ==================================================================
-- AULA OBLIGATORIA PARA LOS ALUMNOS/AS EXTERNOS (publico.html)
--  · evento_inscripciones.alumno_aula; nivel, curso y aula obligatorios.
-- Requiere migracion-charla-solo-familias.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table evento_inscripciones add column if not exists alumno_aula text;

create or replace function evento_inscribir_publico(p_evento_id uuid, p_datos jsonb, p_actividades uuid[] default '{}')
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_grupo uuid := gen_random_uuid();
  v_primera uuid;
  v_id uuid;
  v_act uuid;
  v_solo boolean;
  v_charla boolean;
  v_solo_familias boolean;
begin
  select publico_solo_actividades, pregunta_hijos_colegio, charla_solo_familias into v_solo, v_charla, v_solo_familias from eventos where id = p_evento_id;
  if not found then raise exception 'El evento no existe.'; end if;
  -- Alumno/a externo: nivel, curso y aula obligatorios (p. ej. Primaria 2º B)
  if nullif(p_datos->>'alumno_nombre', '') is not null and (nullif(p_datos->>'alumno_etapa', '') is null
      or nullif(p_datos->>'alumno_curso', '') is null or nullif(p_datos->>'alumno_aula', '') is null) then
    raise exception 'Indica el nivel, el curso y el aula del alumno o alumna (por ejemplo, Primaria 2º B).';
  end if;
  -- Charla abierta: basta con el nombre y el teléfono
  if v_charla and v_solo_familias and (p_datos->>'tiene_hijos_colegio')::boolean is not true then
    raise exception 'Esta charla es solo para familias con alumnos o alumnas en el colegio.';
  end if;
  if v_charla then
    if coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'telefono_contacto'), '') = '' then
      raise exception 'Faltan el nombre y el teléfono.';
    end if;
  elsif coalesce(btrim(p_datos->>'nombre_contacto'), '') = '' or coalesce(btrim(p_datos->>'email_contacto'), '') = '' then
    raise exception 'Faltan el nombre y el email del adulto responsable.';
  end if;
  if v_solo and coalesce(array_length(p_actividades, 1), 0) = 0 then
    raise exception 'Elige al menos una actividad.';
  end if;

  if not v_solo then
    insert into evento_inscripciones (evento_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, alumno_aula, edad, tiene_alergias, alergias, respuesta_extra, respuestas_extra,
      instrucciones, sale_solo, tiene_hijos_colegio)
    values (p_evento_id, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso', nullif(p_datos->>'alumno_aula', ''),
      nullif(p_datos->>'edad', '')::integer, (p_datos->>'tiene_alergias')::boolean, p_datos->>'alergias', p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb),
      p_datos->>'instrucciones', (p_datos->>'sale_solo')::boolean, (p_datos->>'tiene_hijos_colegio')::boolean)
    returning id into v_primera;
  end if;

  foreach v_act in array coalesce(p_actividades, '{}') loop
    insert into evento_inscripciones (evento_id, actividad_id, tipo_miembro, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      alumno_nombre, alumno_apellidos, alumno_etapa, alumno_curso, alumno_aula, edad, respuesta_extra, respuestas_extra)
    values (p_evento_id, v_act, 'publico', v_grupo, p_datos->>'nombre_contacto', p_datos->>'email_contacto', p_datos->>'telefono_contacto',
      p_datos->>'alumno_nombre', p_datos->>'alumno_apellidos', p_datos->>'alumno_etapa', p_datos->>'alumno_curso', nullif(p_datos->>'alumno_aula', ''),
      nullif(p_datos->>'edad', '')::integer, p_datos->>'respuesta_extra', coalesce(p_datos->'respuestas_extra', '[]'::jsonb))
    returning id into v_id;
    v_primera := coalesce(v_primera, v_id);
  end loop;
  return v_primera;
end;
$$;


-- ==================================================================
-- CABALGATA: CADA ADULTO VA EN UNA SOLA FUNCIÓN
--  · Quien se postula a un puesto (Responsable, Reyes, Pajes) no puede
--    apuntarse al evento de ninguna otra forma: ni como acompañante de un
--    alumno/a ni como adulto solo. Y al revés: quien está apuntado no puede
--    postularse. Las inscripciones y postulaciones que ya existen no se tocan.
-- Se puede ejecutar varias veces.
-- ==================================================================

-- ¿Este adulto está apuntado al evento (acompañante o solo), sin quedar fuera del sorteo?
create or replace function _va_en_evento(p_evento uuid, p_adulto uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from evento_inscripciones a
    where a.evento_id = p_evento and a.adulto_id = p_adulto and a.tipo_miembro = 'adulto'
      and a.actividad_id is null and not a.es_voluntario and a.estado <> 'no_ganador');
$$;
revoke all on function _va_en_evento(uuid, uuid) from public, anon;

create or replace function evento_postulaciones_reglas()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  e eventos;
  v_admin boolean := coalesce(is_admin(), false);
  v_elegidos integer;
  v_max integer;
begin
  if tg_op = 'DELETE' then
    if not v_admin then
      select * into e from eventos where id = old.evento_id;
      if old.estado = 'elegido' then
        raise exception 'Ya tiene el puesto de %. Si no podéis, escribid a la Junta.', _nombre_puesto(old.puesto);
      end if;
      if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
      if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
        raise exception 'El plazo para postularse ya ha terminado.';
      end if;
    end if;
    return old;
  end if;

  select * into e from eventos where id = new.evento_id;
  if not found then raise exception 'Evento no encontrado.'; end if;
  if not (new.puesto = any (coalesce(e.puestos, '{}'))) then
    raise exception 'En este evento no se puede postular a %.', _nombre_puesto(new.puesto);
  end if;
  if not exists (select 1 from adultos where id = new.adulto_id and socio_id = new.socio_id) then
    raise exception 'Ese adulto no es de la familia.';
  end if;
  if (select datos_revisados_en from socios where id = new.socio_id) is null then
    if v_admin then
      raise exception 'Esta familia no tiene los datos confirmados: no puede participar en eventos hasta que los confirme (Listados → Datos sin confirmar).';
    end if;
    raise exception 'Antes de postularos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  if tg_op = 'INSERT' and not v_admin then
    if e.sorteo_realizado then raise exception 'El sorteo ya se hizo.'; end if;
    if e.fecha_apertura_socios is not null and e.fecha_apertura_socios > now() then
      raise exception 'Todavía no se puede postular: la inscripción no está abierta.';
    end if;
    if e.fecha_cierre_inscripcion is not null and e.fecha_cierre_inscripcion <= now() then
      raise exception 'El plazo para postularse ya ha terminado.';
    end if;
  end if;

  if exists (select 1 from evento_postulaciones p where p.evento_id = new.evento_id and p.adulto_id = new.adulto_id and p.id <> new.id) then
    raise exception 'Cada persona puede postularse a un solo puesto.';
  end if;
  -- (solo al postularse o cambiar de persona: el sorteo de puestos no se para por casos antiguos)
  if (tg_op = 'INSERT' or new.adulto_id is distinct from old.adulto_id) and _va_en_evento(new.evento_id, new.adulto_id) then
    raise exception 'Ya está apuntado/a al evento: cada adulto va en una sola función.';
  end if;

  if new.estado = 'elegido' and (tg_op = 'INSERT' or old.estado is distinct from 'elegido' or old.puesto is distinct from new.puesto) then
    -- Antes del sorteo, a mano solo los pajes reservados; después, todas las plazas del puesto
    v_max := case when e.sorteo_realizado then (case when new.puesto = 'paje' then 2 else 1 end)
                  when new.puesto = 'paje' then e.pajes_reservados else 0 end;
    select count(*) into v_elegidos from evento_postulaciones
    where evento_id = new.evento_id and puesto = new.puesto and estado = 'elegido' and id <> new.id;
    if v_elegidos >= v_max then
      if not e.sorteo_realizado and v_max = 0 then
        raise exception '% se sortea: no se puede asignar a mano antes del sorteo.', _nombre_puesto(new.puesto);
      end if;
      raise exception 'Ya están asignadas todas las plazas de %.', _nombre_puesto(new.puesto);
    end if;
  end if;
  return new;
end;
$$;

-- Al revés: quien se ha postulado a un puesto no puede apuntarse al evento
-- (como adulto, solo o acompañante, ni dejar que se le añada un alumno/a)
create or replace function evento_inscripciones_postulados()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_puesto text;
begin
  if new.actividad_id is not null or new.es_voluntario or new.estado = 'no_ganador' then return new; end if;
  -- Solo al apuntarse o cambiar de persona o de pareja (el sorteo no se para por casos antiguos)
  if tg_op = 'UPDATE' and new.adulto_id is not distinct from old.adulto_id and new.alumno_id is not distinct from old.alumno_id
     and new.grupo_id is not distinct from old.grupo_id then return new; end if;
  select p.puesto into v_puesto
  from evento_postulaciones p
  where p.evento_id = new.evento_id
    and p.adulto_id in (
      select new.adulto_id where new.tipo_miembro = 'adulto'
      union
      select a.adulto_id from evento_inscripciones a
      where new.tipo_miembro = 'alumno' and new.grupo_id is not null and a.grupo_id = new.grupo_id
        and a.tipo_miembro = 'adulto' and a.id <> new.id)
  limit 1;
  if v_puesto is not null then
    raise exception 'Se ha postulado como %: cada adulto va en una sola función, no puede apuntarse también al evento.', _nombre_puesto(v_puesto);
  end if;
  return new;
end;
$$;
drop trigger if exists trg_evento_inscripciones_postulados on evento_inscripciones;
create trigger trg_evento_inscripciones_postulados before insert or update of grupo_id, adulto_id, alumno_id, estado on evento_inscripciones
  for each row execute function evento_inscripciones_postulados();

create or replace function evento_postulaciones_junta(p_evento uuid)
returns table (id uuid, puesto text, estado text, adulto_id uuid, nombre text, apellidos text, movil text, email text,
               numero_socio text, acompana boolean, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not coalesce(is_admin(), false) then raise exception 'Solo la Junta puede ver esto.'; end if;
  return query
  select p.id, p.puesto, p.estado, p.adulto_id, a.nombre, a.apellidos, a.movil, a.email, s.numero_socio_completo,
         _va_en_evento(p.evento_id, p.adulto_id), p.created_at
  from evento_postulaciones p join adultos a on a.id = p.adulto_id join socios s on s.id = p.socio_id
  where p.evento_id = p_evento
  order by p.created_at;
end;
$$;


-- ==================================================================
-- GESTIÓN DE LA CABALGATA (después del sorteo)
--  · Los elegidos (parejas alumno/a + adulto y puestos: Responsable,
--    Reyes, Pajes) confirman si van antes de la fecha que pone la Junta.
--    Si dicen que no o se pasa el plazo, la plaza pasa sola al primer
--    suplente, que tiene su propio plazo para confirmar.
--  · Los que no salieron en el sorteo quedan ordenados como suplentes
--    (suplente_orden: 1 = primer suplente).
--  · Disfraz de los alumnos/as que han salido: fotos, precio y qué incluye;
--    las familias pagan por transferencia y suben el justificante
--    (comprobantes_pago tipo 'disfraz_evento'), que verifica la Junta.
--  · Instrucciones para las familias (lo que tienen que llevar).
-- Se puede ejecutar varias veces.
-- ==================================================================

-- Datos de la gestión en el evento
alter table eventos add column if not exists gestion_confirmar_hasta timestamptz;
alter table eventos add column if not exists gestion_horas_suplente integer not null default 48;
alter table eventos add column if not exists disfraz_precio numeric(8,2);
alter table eventos add column if not exists disfraz_incluye text;
alter table eventos add column if not exists disfraz_fotos text[] not null default '{}';
alter table eventos add column if not exists gestion_instrucciones text;

-- Confirmación y suplentes de las parejas (en todas las filas del grupo)
alter table evento_inscripciones add column if not exists suplente_orden integer;
alter table evento_inscripciones add column if not exists asistencia text;
alter table evento_inscripciones add column if not exists asistencia_en timestamptz;
alter table evento_inscripciones add column if not exists confirmar_hasta timestamptz;
alter table evento_inscripciones add column if not exists promovido_en timestamptz;
alter table evento_inscripciones drop constraint if exists evento_inscripciones_asistencia_check;
alter table evento_inscripciones add constraint evento_inscripciones_asistencia_check
  check (asistencia is null or asistencia in ('si', 'no', 'caducada'));

-- Lo mismo para los puestos
alter table evento_postulaciones add column if not exists suplente_orden integer;
alter table evento_postulaciones add column if not exists asistencia text;
alter table evento_postulaciones add column if not exists asistencia_en timestamptz;
alter table evento_postulaciones add column if not exists confirmar_hasta timestamptz;
alter table evento_postulaciones add column if not exists promovido_en timestamptz;
alter table evento_postulaciones drop constraint if exists evento_postulaciones_asistencia_check;
alter table evento_postulaciones add constraint evento_postulaciones_asistencia_check
  check (asistencia is null or asistencia in ('si', 'no', 'caducada'));

-- Justificante del disfraz: va con la inscripción del alumno/a
alter table comprobantes_pago drop constraint if exists comprobantes_pago_tipo_check;
alter table comprobantes_pago add constraint comprobantes_pago_tipo_check
  check (tipo in ('cuota_socio', 'invitado_evento', 'mochila_no_socio', 'disfraz_evento'));
alter table comprobantes_pago drop constraint if exists comprobantes_pago_referencia_check;   -- nombre que tiene en Supabase
alter table comprobantes_pago drop constraint if exists comprobantes_pago_check;
alter table comprobantes_pago add constraint comprobantes_pago_check check (
  (tipo = 'cuota_socio' and socio_id is not null) or
  (tipo in ('invitado_evento', 'disfraz_evento') and evento_inscripcion_id is not null) or
  (tipo = 'mochila_no_socio' and mochila_cola_id is not null));

drop policy if exists "familia sube el justificante del disfraz" on comprobantes_pago;
create policy "familia sube el justificante del disfraz" on comprobantes_pago for insert
  with check (
    tipo = 'disfraz_evento' and socio_id = mi_socio_id() and not verificado
    and exists (select 1 from evento_inscripciones i
                where i.id = evento_inscripcion_id and i.socio_id = mi_socio_id()
                  and i.tipo_miembro = 'alumno' and i.estado = 'ganador'));

-- Lo que ve cada familia en la página de la Cabalgata: sus parejas y sus
-- puestos, con el puesto de suplente (1 = primer suplente) contado entre
-- los que siguen esperando
create or replace function cabalgata_mi_estado(p_evento uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  with suplentes as (
    select grupo_id, dense_rank() over (order by suplente_orden) as puesto_suplente
    from evento_inscripciones
    where evento_id = p_evento and suplente_orden is not null and estado = 'no_ganador'
      and actividad_id is null and not es_voluntario and tipo_miembro = 'alumno'
  ), mias as (
    select i.grupo_id,
      jsonb_agg(jsonb_build_object(
        'id', i.id, 'tipo', i.tipo_miembro, 'estado', i.estado, 'asistencia', i.asistencia,
        'confirmar_hasta', i.confirmar_hasta, 'promovido_en', i.promovido_en,
        'nombre', coalesce(trim(al.nombre || ' ' || coalesce(al.apellidos, '')), trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
                           trim(coalesce(i.nombre_invitado, '') || ' ' || coalesce(i.apellidos_invitado, ''))),
        'pago', (select jsonb_build_object('verificado', c.verificado, 'subido', c.created_at)
                 from comprobantes_pago c where c.evento_inscripcion_id = i.id and c.tipo = 'disfraz_evento'
                 order by c.created_at desc limit 1)
      ) order by i.tipo_miembro desc) as personas
    from evento_inscripciones i
    left join alumnos al on al.id = i.alumno_id
    left join adultos ad on ad.id = i.adulto_id
    where i.evento_id = p_evento and i.socio_id = mi_socio_id() and i.actividad_id is null
      and not i.es_voluntario and i.grupo_id is not null
    group by i.grupo_id
  )
  select jsonb_build_object(
    'parejas', coalesce((select jsonb_agg(jsonb_build_object('grupo', m.grupo_id, 'personas', m.personas,
                         'suplente', (select s.puesto_suplente from suplentes s where s.grupo_id = m.grupo_id limit 1))) from mias m), '[]'),
    'puestos', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'puesto', p.puesto, 'estado', p.estado, 'asistencia', p.asistencia,
        'confirmar_hasta', p.confirmar_hasta, 'promovido_en', p.promovido_en,
        'nombre', trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
        'suplente', case when p.suplente_orden is not null and p.estado = 'no_elegido' then
          (select count(*) from evento_postulaciones q where q.evento_id = p.evento_id and q.puesto = p.puesto
             and q.estado = 'no_elegido' and q.suplente_orden is not null and q.suplente_orden <= p.suplente_orden) end))
      from evento_postulaciones p join adultos ad on ad.id = p.adulto_id
      where p.evento_id = p_evento and p.socio_id = mi_socio_id()), '[]'));
$$;
revoke all on function cabalgata_mi_estado(uuid) from public, anon;
grant execute on function cabalgata_mi_estado(uuid) to authenticated;

-- Historial de avisos: el aviso a los elegidos para que confirmen
alter table difusiones drop constraint if exists difusiones_canal_check;
alter table difusiones add constraint difusiones_canal_check check (canal in ('aviso', 'circular', 'recogida', 'incompletas', 'sin_recoger', 'cabalgata-confirmar', 'cabalgata-situacion'));


-- ==================================================================
-- CABALGATA: TALLA Y COLOR DEL DISFRAZ
--  · El evento tiene sus tallas y colores (por defecto: 5 a 6 años,
--    7 a 9 años, 10 a 12 años; Verde, Azul, Rojo).
--  · Cada familia elige, con un clic, la talla y el color del disfraz de
--    cada alumno/a que ha salido en el sorteo (evento_disfraces).
-- Requiere migracion-cabalgata-gestion.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists disfraz_tallas text[] not null default '{"5 a 6 años","7 a 9 años","10 a 12 años"}';
alter table eventos add column if not exists disfraz_colores text[] not null default '{"Verde","Azul","Rojo"}';

create table if not exists evento_disfraces (
  evento_inscripcion_id uuid primary key references evento_inscripciones(id) on delete cascade,
  talla text,
  color text,
  updated_at timestamptz not null default now()
);
alter table evento_disfraces enable row level security;

drop policy if exists "admin ve los disfraces" on evento_disfraces;
create policy "admin ve los disfraces" on evento_disfraces for select using (is_admin());

-- La familia elige la talla y el color: solo de sus alumnos/as con plaza y
-- solo entre las tallas y colores del evento
create or replace function cabalgata_elegir_disfraz(p_inscripcion uuid, p_talla text, p_color text)
returns void language plpgsql security definer set search_path = public as $$
declare v eventos%rowtype;
begin
  select e.* into v from evento_inscripciones i join eventos e on e.id = i.evento_id
   where i.id = p_inscripcion and i.socio_id = mi_socio_id() and i.tipo_miembro = 'alumno' and i.estado = 'ganador';
  if not found then raise exception 'Este alumno o alumna no tiene plaza.'; end if;
  if p_talla is not null and not (p_talla = any (v.disfraz_tallas)) then raise exception 'Esa talla no está disponible.'; end if;
  if p_color is not null and not (p_color = any (v.disfraz_colores)) then raise exception 'Ese color no está disponible.'; end if;
  insert into evento_disfraces (evento_inscripcion_id, talla, color, updated_at)
  values (p_inscripcion, p_talla, p_color, now())
  on conflict (evento_inscripcion_id) do update
    set talla = coalesce(excluded.talla, evento_disfraces.talla),
        color = coalesce(excluded.color, evento_disfraces.color),
        updated_at = now();
end;
$$;
revoke all on function cabalgata_elegir_disfraz(uuid, text, text) from public, anon;
grant execute on function cabalgata_elegir_disfraz(uuid, text, text) to authenticated;

-- Lo que ve la familia: también la talla y el color elegidos
create or replace function cabalgata_mi_estado(p_evento uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  with suplentes as (
    select grupo_id, dense_rank() over (order by suplente_orden) as puesto_suplente
    from evento_inscripciones
    where evento_id = p_evento and suplente_orden is not null and estado = 'no_ganador'
      and actividad_id is null and not es_voluntario and tipo_miembro = 'alumno'
  ), mias as (
    select i.grupo_id,
      jsonb_agg(jsonb_build_object(
        'id', i.id, 'tipo', i.tipo_miembro, 'estado', i.estado, 'asistencia', i.asistencia,
        'confirmar_hasta', i.confirmar_hasta, 'promovido_en', i.promovido_en,
        'nombre', coalesce(trim(al.nombre || ' ' || coalesce(al.apellidos, '')), trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
                           trim(coalesce(i.nombre_invitado, '') || ' ' || coalesce(i.apellidos_invitado, ''))),
        'disfraz', (select jsonb_build_object('talla', d.talla, 'color', d.color) from evento_disfraces d where d.evento_inscripcion_id = i.id),
        'pago', (select jsonb_build_object('verificado', c.verificado, 'subido', c.created_at)
                 from comprobantes_pago c where c.evento_inscripcion_id = i.id and c.tipo = 'disfraz_evento'
                 order by c.created_at desc limit 1)
      ) order by i.tipo_miembro desc) as personas
    from evento_inscripciones i
    left join alumnos al on al.id = i.alumno_id
    left join adultos ad on ad.id = i.adulto_id
    where i.evento_id = p_evento and i.socio_id = mi_socio_id() and i.actividad_id is null
      and not i.es_voluntario and i.grupo_id is not null
    group by i.grupo_id
  )
  select jsonb_build_object(
    'parejas', coalesce((select jsonb_agg(jsonb_build_object('grupo', m.grupo_id, 'personas', m.personas,
                         'suplente', (select s.puesto_suplente from suplentes s where s.grupo_id = m.grupo_id limit 1))) from mias m), '[]'),
    'puestos', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'puesto', p.puesto, 'estado', p.estado, 'asistencia', p.asistencia,
        'confirmar_hasta', p.confirmar_hasta, 'promovido_en', p.promovido_en,
        'nombre', trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
        'suplente', case when p.suplente_orden is not null and p.estado = 'no_elegido' then
          (select count(*) from evento_postulaciones q where q.evento_id = p.evento_id and q.puesto = p.puesto
             and q.estado = 'no_elegido' and q.suplente_orden is not null and q.suplente_orden <= p.suplente_orden) end))
      from evento_postulaciones p join adultos ad on ad.id = p.adulto_id
      where p.evento_id = p_evento and p.socio_id = mi_socio_id()), '[]'));
$$;
revoke all on function cabalgata_mi_estado(uuid) from public, anon;
grant execute on function cabalgata_mi_estado(uuid) to authenticated;


-- ==================================================================
-- CABALGATA: LA JUNTA VE LA PÁGINA COMO LA VE UNA FAMILIA
--  · cabalgata_estado_familia(evento, socio): lo mismo que ve esa familia
--    en cabalgata.html (solo superadmin; no cambia nada).
-- Requiere migracion-cabalgata-disfraz.sql. Se puede ejecutar varias veces.
-- ==================================================================

create or replace function cabalgata_estado_familia(p_evento uuid, p_socio uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  -- Solo la cuenta principal (superadmin), para ver la página como la ve una familia
  with suplentes as (
    select grupo_id, dense_rank() over (order by suplente_orden) as puesto_suplente
    from evento_inscripciones
    where evento_id = p_evento and suplente_orden is not null and estado = 'no_ganador'
      and actividad_id is null and not es_voluntario and tipo_miembro = 'alumno'
  ), mias as (
    select i.grupo_id,
      jsonb_agg(jsonb_build_object(
        'id', i.id, 'tipo', i.tipo_miembro, 'estado', i.estado, 'asistencia', i.asistencia,
        'confirmar_hasta', i.confirmar_hasta, 'promovido_en', i.promovido_en,
        'nombre', coalesce(trim(al.nombre || ' ' || coalesce(al.apellidos, '')), trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
                           trim(coalesce(i.nombre_invitado, '') || ' ' || coalesce(i.apellidos_invitado, ''))),
        'disfraz', (select jsonb_build_object('talla', d.talla, 'color', d.color) from evento_disfraces d where d.evento_inscripcion_id = i.id),
        'pago', (select jsonb_build_object('verificado', c.verificado, 'subido', c.created_at)
                 from comprobantes_pago c where c.evento_inscripcion_id = i.id and c.tipo = 'disfraz_evento'
                 order by c.created_at desc limit 1)
      ) order by i.tipo_miembro desc) as personas
    from evento_inscripciones i
    left join alumnos al on al.id = i.alumno_id
    left join adultos ad on ad.id = i.adulto_id
    where i.evento_id = p_evento and i.socio_id = p_socio and i.actividad_id is null
      and not i.es_voluntario and i.grupo_id is not null
    group by i.grupo_id
  )
  select jsonb_build_object(
    'parejas', coalesce((select jsonb_agg(jsonb_build_object('grupo', m.grupo_id, 'personas', m.personas,
                         'suplente', (select s.puesto_suplente from suplentes s where s.grupo_id = m.grupo_id limit 1))) from mias m), '[]'),
    'puestos', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'puesto', p.puesto, 'estado', p.estado, 'asistencia', p.asistencia,
        'confirmar_hasta', p.confirmar_hasta, 'promovido_en', p.promovido_en,
        'nombre', trim(ad.nombre || ' ' || coalesce(ad.apellidos, '')),
        'suplente', case when p.suplente_orden is not null and p.estado = 'no_elegido' then
          (select count(*) from evento_postulaciones q where q.evento_id = p.evento_id and q.puesto = p.puesto
             and q.estado = 'no_elegido' and q.suplente_orden is not null and q.suplente_orden <= p.suplente_orden) end))
      from evento_postulaciones p join adultos ad on ad.id = p.adulto_id
      where p.evento_id = p_evento and p.socio_id = p_socio), '[]'))
  where coalesce(es_admin_principal(), false);
$$;
revoke all on function cabalgata_estado_familia(uuid, uuid) from public, anon;
grant execute on function cabalgata_estado_familia(uuid, uuid) to authenticated;


-- Cabalgata: imagen con la guía de tallas del vestuario
alter table eventos add column if not exists disfraz_guia_tallas text;


-- ==================================================================
-- CABALGATA: VESTUARIO POR COLORES, CON PRECIO POR TALLA
--  · eventos.disfraz_config = {
--      "precios": { "5 a 6 años": 16.65, ... },                 precio de cada talla
--      "colores": { "Verde": { "fotos": [url, url, url],        hasta 3 fotos por color
--                              "tallas": ["5 a 6 años", ...] } } tallas que hay de ese color
--    }
--  · La familia elige color y, de ese color, una talla de las que hay.
--    Si cambia a un color que no tiene la talla elegida, la talla se borra.
--  · El justificante solo se puede subir con color y talla elegidos.
-- Requiere migracion-cabalgata-disfraz.sql. Se puede ejecutar varias veces.
-- ==================================================================

alter table eventos add column if not exists disfraz_config jsonb not null default '{}';

create or replace function cabalgata_elegir_disfraz(p_inscripcion uuid, p_talla text, p_color text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v eventos%rowtype;
  v_talla text; v_color text;
  v_tallas_color jsonb;
begin
  select e.* into v from evento_inscripciones i join eventos e on e.id = i.evento_id
   where i.id = p_inscripcion and i.socio_id = mi_socio_id() and i.tipo_miembro = 'alumno' and i.estado = 'ganador';
  if not found then raise exception 'Este alumno o alumna no tiene plaza.'; end if;
  select talla, color into v_talla, v_color from evento_disfraces where evento_inscripcion_id = p_inscripcion;
  v_talla := coalesce(p_talla, v_talla);
  v_color := coalesce(p_color, v_color);
  if p_color is not null and not (p_color = any (v.disfraz_colores)) then raise exception 'Ese color no está disponible.'; end if;
  if p_talla is not null and not (p_talla = any (v.disfraz_tallas)) then raise exception 'Esa talla no está disponible.'; end if;
  -- Tallas que hay de ese color (si la Junta las ha marcado)
  v_tallas_color := v.disfraz_config -> 'colores' -> v_color -> 'tallas';
  if v_color is not null and v_talla is not null and jsonb_typeof(v_tallas_color) = 'array' and not (v_tallas_color ? v_talla) then
    if p_talla is not null then raise exception 'Esa talla no la hay en ese color.'; end if;
    v_talla := null;   -- ha cambiado de color y su talla no está: tiene que volver a elegirla
  end if;
  insert into evento_disfraces (evento_inscripcion_id, talla, color, updated_at)
  values (p_inscripcion, v_talla, v_color, now())
  on conflict (evento_inscripcion_id) do update set talla = excluded.talla, color = excluded.color, updated_at = now();
end;
$$;
revoke all on function cabalgata_elegir_disfraz(uuid, text, text) from public, anon;
grant execute on function cabalgata_elegir_disfraz(uuid, text, text) to authenticated;

-- El justificante, solo con color y talla elegidos
drop policy if exists "familia sube el justificante del disfraz" on comprobantes_pago;
create policy "familia sube el justificante del disfraz" on comprobantes_pago for insert
  with check (
    tipo = 'disfraz_evento' and socio_id = mi_socio_id() and not verificado
    and exists (select 1 from evento_inscripciones i
                join evento_disfraces d on d.evento_inscripcion_id = i.id and d.talla is not null and d.color is not null
                where i.id = evento_inscripcion_id and i.socio_id = mi_socio_id()
                  and i.tipo_miembro = 'alumno' and i.estado = 'ganador'));


-- ============================================================
-- Arreglo: las familias no podían registrar el justificante del vestuario.
-- La regla comprobaba la talla elegida leyendo evento_disfraces, que las familias
-- no pueden leer, así que siempre salía "no". Además no comprobaba que el
-- justificante fuera del alumno o alumna para el que se sube.
-- Ahora la comprobación la hace una función que sí puede leerlo.

create or replace function puede_subir_justificante_vestuario(p_inscripcion uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1
    from evento_inscripciones i
    join evento_disfraces d on d.evento_inscripcion_id = i.id
    where i.id = p_inscripcion
      and i.socio_id = mi_socio_id()
      and i.tipo_miembro = 'alumno'
      and i.estado = 'ganador'
      and d.talla is not null and d.color is not null);
$$;
revoke all on function puede_subir_justificante_vestuario(uuid) from public, anon;
grant execute on function puede_subir_justificante_vestuario(uuid) to authenticated;

drop policy if exists "familia sube el justificante del disfraz" on comprobantes_pago;
create policy "familia sube el justificante del disfraz" on comprobantes_pago for insert
  with check (
    tipo = 'disfraz_evento' and socio_id = mi_socio_id() and not verificado
    and puede_subir_justificante_vestuario(comprobantes_pago.evento_inscripcion_id));


-- ============================================================
-- Sorteos (todos los eventos menos la Cabalgata, que ya los tiene):
-- número de suplentes que se sacan en el sorteo. Los suplentes quedan con
-- estado 'no_ganador' y suplente_orden 1, 2, 3…; si queda libre una plaza,
-- entra solo el primero (función programada evento-suplentes).
alter table eventos add column if not exists num_suplentes integer not null default 0;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'eventos_num_suplentes_check') then
    alter table eventos add constraint eventos_num_suplentes_check check (num_suplentes >= 0);
  end if;
end $$;
-- (evento_inscripciones.suplente_orden y promovido_en ya existen: migración de la gestión de la Cabalgata)
alter table evento_inscripciones add column if not exists suplente_orden integer;
alter table evento_inscripciones add column if not exists promovido_en timestamptz;


-- ============================================================
-- Mochila: la Junta (cualquier admin) cambia a mano el día y la hora de la
-- entrega y de la devolución, antes de asignar o después (turno asignado,
-- aceptado o con la mochila en casa).
-- Las horas van por día: si un día tiene horario propio, vale ese; si no,
-- el horario general (mochila_config). Así, si el turno pasa a otra familia
-- con las mismas fechas, las horas van con las fechas.

create table if not exists mochila_dias (
  fecha date primary key,
  recogida_desde time, recogida_hasta time,
  devolucion_desde time, devolucion_hasta time,
  updated_at timestamptz not null default now(),
  check (recogida_desde is null or recogida_hasta is null or recogida_desde < recogida_hasta),
  check (devolucion_desde is null or devolucion_hasta is null or devolucion_desde < devolucion_hasta)
);
alter table mochila_dias enable row level security;
drop policy if exists "todos ven los horarios de la mochila" on mochila_dias;
create policy "todos ven los horarios de la mochila" on mochila_dias for select using (true);
grant select on mochila_dias to anon, authenticated;

-- Tramo de un día: 'de 17:30 a 18:00' (p_tipo: 'recogida' o 'devolucion')
create or replace function mochila_tramo(p_fecha date, p_tipo text)
returns text language sql stable security definer set search_path = public as $$
  select 'de ' || to_char(coalesce(case when p_tipo = 'recogida' then d.recogida_desde else d.devolucion_desde end,
                                   case when p_tipo = 'recogida' then c.recogida_desde else c.devolucion_desde end), 'HH24:MI')
      || ' a ' || to_char(coalesce(case when p_tipo = 'recogida' then d.recogida_hasta else d.devolucion_hasta end,
                                   case when p_tipo = 'recogida' then c.recogida_hasta else c.devolucion_hasta end), 'HH24:MI')
  from mochila_config c left join mochila_dias d on d.fecha = p_fecha
  where c.id = 1;
$$;
grant execute on function mochila_tramo(date, text) to anon, authenticated;

-- Horario de un día concreto (la Junta)
create or replace function mochila_admin_horario(p_fecha date, p_tipo text, p_desde time, p_hasta time)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  if p_fecha is null or p_desde is null or p_hasta is null then raise exception 'Pon el día y las horas.'; end if;
  if p_desde >= p_hasta then raise exception 'La hora de fin tiene que ser después de la de inicio.'; end if;
  if p_tipo = 'recogida' then
    insert into mochila_dias (fecha, recogida_desde, recogida_hasta) values (p_fecha, p_desde, p_hasta)
    on conflict (fecha) do update set recogida_desde = p_desde, recogida_hasta = p_hasta, updated_at = now();
  elsif p_tipo = 'devolucion' then
    insert into mochila_dias (fecha, devolucion_desde, devolucion_hasta) values (p_fecha, p_desde, p_hasta)
    on conflict (fecha) do update set devolucion_desde = p_desde, devolucion_hasta = p_hasta, updated_at = now();
  else raise exception 'Tipo de horario no válido.';
  end if;
end;
$$;
revoke all on function mochila_admin_horario(date, text, time, time) from public, anon;
grant execute on function mochila_admin_horario(date, text, time, time) to authenticated;

-- Cambiar las fechas de una familia con turno o con la mochila (la Junta)
create or replace function mochila_admin_fechas(p_id uuid, p_entrega date, p_devolucion date)
returns void language plpgsql security definer set search_path = public as $$
declare e mochila_cola;
begin
  if not is_admin() then raise exception 'Solo la Junta puede hacer esto.'; end if;
  select * into e from mochila_cola where id = p_id for update;
  if not found then raise exception 'Esa familia ya no está en la lista.'; end if;
  if e.estado not in ('asignada', 'aceptada', 'la_tiene') then raise exception 'Esa familia no tiene turno.'; end if;
  if e.estado = 'la_tiene' then p_entrega := e.fecha_entrega; end if;   -- ya se la llevó
  if p_entrega is null or p_devolucion is null then raise exception 'Pon la fecha de entrega y la de devolución.'; end if;
  if p_devolucion <= p_entrega then raise exception 'La fecha de devolución tiene que ser posterior a la de entrega.'; end if;
  update mochila_cola set fecha_entrega = p_entrega, fecha_devolucion_prevista = p_devolucion where id = p_id;
end;
$$;
revoke all on function mochila_admin_fechas(uuid, date, date) from public, anon;
grant execute on function mochila_admin_fechas(uuid, date, date) to authenticated;

-- Lo que ve la familia: también las horas de sus días
create or replace function mochila_mi_estado()
returns jsonb language plpgsql security definer set search_path = public stable as $$
declare
  e mochila_cola;
  v_esperan integer;
  v_prestada boolean;
  v_carta timestamptz;
  v_viernes date;
begin
  select count(*) filter (where estado <> 'la_tiene'), bool_or(estado = 'la_tiene')
    into v_esperan, v_prestada from mochila_cola;
  select firmado_en into v_carta from mochila_compromisos where socio_id = mi_socio_id();
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then
    return jsonb_build_object('apuntada', false, 'esperan', v_esperan, 'prestada', coalesce(v_prestada, false), 'carta_firmada_en', v_carta);
  end if;
  v_viernes := case when e.estado = 'asignada' then coalesce(e.fecha_entrega, mochila_viernes_recogida()) end;
  return jsonb_build_object(
    'apuntada', true,
    'estado', e.estado,
    'puesto', e.posicion - case when coalesce(v_prestada, false) and e.estado <> 'la_tiene' then 1 else 0 end,
    'esperan', v_esperan,
    'prestada', coalesce(v_prestada, false),
    'hay_detras', exists (select 1 from mochila_cola where estado = 'espera' and posicion > e.posicion),
    'notificado_en', e.notificado_en,
    'fecha_entrega', e.fecha_entrega,
    'fecha_devolucion_prevista', e.fecha_devolucion_prevista,
    -- con turno pero sin aceptar: qué viernes la recogería
    'viernes_recogida', v_viernes,
    'hora_recogida', mochila_tramo(coalesce(e.fecha_entrega, v_viernes), 'recogida'),
    'hora_devolucion', mochila_tramo(coalesce(e.fecha_devolucion_prevista, coalesce(e.fecha_entrega, v_viernes) + 7), 'devolucion'),
    'carta_firmada_en', v_carta
  );
end;
$$;
grant execute on function mochila_mi_estado() to authenticated;


-- ============================================================
-- Mochila Jugona Exploradora: registro de todo lo que pasa (quién se apunta,
-- a quién le llega el turno, quién acepta, pasa el turno, no contesta en 24 h,
-- se desapunta, se la lleva, la devuelve, cambios de la Junta y los emails).
-- Lo escribe solo la base de datos (disparador en mochila_cola) y las funciones
-- de Netlify (emails). La Junta lo ve en Panel → Mochila → Registro.

create table if not exists mochila_registro (
  id uuid primary key default gen_random_uuid(),
  creado_en timestamptz not null default now(),
  mochila_cola_id uuid,                 -- sin FK: la fila de la lista puede desaparecer
  socio_id uuid references socios(id) on delete set null,
  familia text not null,                -- nombre en ese momento
  accion text not null,                 -- apuntada, turno, aceptada, pasa_turno, caducada, desapuntada, quitada, entregada, devuelta, fechas, puesto, email, email_error
  detalle text,
  quien text                            -- 'familia', 'junta: <nombre>', 'automatico'
);
create index if not exists mochila_registro_fecha on mochila_registro (creado_en desc);
alter table mochila_registro enable row level security;
drop policy if exists "admins ven el registro de la mochila" on mochila_registro;
create policy "admins ven el registro de la mochila" on mochila_registro for select using (is_admin());
grant select on mochila_registro to authenticated;

create or replace function mochila_nombre_familia(e mochila_cola)
returns text language sql stable security definer set search_path = public as $$
  select case when e.tipo = 'socio' then
    coalesce((select coalesce(s.numero_socio_completo || ' · ', '') || coalesce(string_agg(a.nombre || ' ' || coalesce(a.apellidos, ''), ' y ' order by a.created_at), '')
              from socios s left join adultos a on a.socio_id = s.id where s.id = e.socio_id group by s.numero_socio_completo), 'Familia socia')
  else coalesce(e.nombre_contacto, '') || ' (no socia)' end;
$$;

create or replace function mochila_registrar()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  e mochila_cola := coalesce(new, old);
  v_quien text;
  v_familia text;
  v_acc text; v_det text;
  dia text;
begin
  -- Quién lo hace: sin usuario = automático (crono o función del servidor)
  if auth.uid() is null then v_quien := 'automatico';
  elsif is_admin() and (e.socio_id is null or e.socio_id is distinct from mi_socio_id()) then
    v_quien := 'junta: ' || coalesce((select nombre || ' ' || coalesce(apellidos, '') from adultos where id = auth.uid()), '');
  else v_quien := 'familia';
  end if;
  v_familia := mochila_nombre_familia(e);

  if tg_op = 'INSERT' then
    v_acc := 'apuntada'; v_det := 'Se apunta a la lista en el puesto ' || new.posicion || '.';
  elsif tg_op = 'DELETE' then
    if old.estado = 'la_tiene' then v_acc := 'devuelta'; v_det := 'Devuelve la mochila.';
    elsif old.estado = 'asignada' and v_quien = 'automatico' and old.notificado_en < now() - interval '24 hours' then
      v_acc := 'caducada'; v_det := 'No acepta el turno en 24 horas: sale de la lista.';
    elsif v_quien like 'junta:%' then v_acc := 'quitada'; v_det := 'La Junta la quita de la lista' || case when old.estado in ('asignada', 'aceptada') then ' (tenía el turno).' else '.' end;
    else v_acc := 'desapuntada'; v_det := 'Se desapunta de la lista' || case when old.estado in ('asignada', 'aceptada') then ' (tenía el turno).' else '.' end;
    end if;
  else  -- UPDATE
    dia := case when new.fecha_entrega is not null then ' Entrega: ' || to_char(new.fecha_entrega, 'DD/MM/YYYY') || ', devolución: ' || to_char(new.fecha_devolucion_prevista, 'DD/MM/YYYY') || '.' else '' end;
    if new.estado is distinct from old.estado then
      if new.estado = 'asignada' then v_acc := 'turno';
        v_det := case when v_quien like 'junta:%' then 'La Junta le asigna el turno.' else 'Le llega el turno (la familia anterior lo pasó, se desapuntó o no contestó).' end || dia;
      elsif new.estado = 'aceptada' then v_acc := 'aceptada'; v_det := 'Acepta el turno («La queremos»).' || dia;
      elsif new.estado = 'la_tiene' then v_acc := 'entregada'; v_det := 'Se lleva la mochila.' || dia;
      elsif new.estado = 'espera' and old.estado = 'asignada' then v_acc := 'pasa_turno'; v_det := 'Pasa el turno («Esperar una semana más»). Nuevo puesto: ' || new.posicion || '.';
      elsif new.estado = 'espera' then v_acc := 'turno'; v_det := 'Vuelve a la lista de espera.';
      end if;
    elsif new.fecha_entrega is distinct from old.fecha_entrega or new.fecha_devolucion_prevista is distinct from old.fecha_devolucion_prevista then
      v_acc := 'fechas'; v_det := 'Cambian las fechas.' || dia;
    elsif new.posicion is distinct from old.posicion and v_quien like 'junta:%' then
      v_acc := 'puesto'; v_det := 'La Junta la cambia de puesto: del ' || old.posicion || ' al ' || new.posicion || '.';
    end if;
  end if;
  if v_acc is not null then
    insert into mochila_registro (mochila_cola_id, socio_id, familia, accion, detalle, quien)
    values (e.id, e.socio_id, v_familia, v_acc, v_det, v_quien);
  end if;
  return coalesce(new, old);
end;
$$;

drop trigger if exists mochila_cola_registro on mochila_cola;
create trigger mochila_cola_registro after insert or update or delete on mochila_cola
  for each row execute function mochila_registrar();

-- Lo que ya había: los préstamos de la Mochila (mochila_historial), para que el registro no empiece vacío
insert into mochila_registro (creado_en, socio_id, familia, accion, detalle, quien)
select h.created_at, h.socio_id, coalesce(h.numero_socio_completo || ' · ', '') || h.nombre_familia, 'devuelta',
       'Préstamo del ' || to_char(h.fecha_entrega, 'DD/MM/YYYY') || ' al ' || to_char(h.fecha_devolucion, 'DD/MM/YYYY') || ' (anterior al registro).', 'automatico'
from mochila_historial h
where not exists (select 1 from mochila_registro r where r.accion = 'devuelta' and r.detalle like '%(anterior al registro).' and r.creado_en = h.created_at);


-- ============================================================
-- Mochila: quien ha pasado el turno de una semana («Esperar una semana más»)
-- no vuelve a recibir el turno de ESA semana. Antes, si dos familias seguidas
-- lo pasaban (o la siguiente no contestaba), el turno volvía a la primera y
-- podía quedar dando vueltas entre las dos.
-- El turno de esa semana pasa a la siguiente que espera y NO la ha pasado ya;
-- las que la han pasado se quedan delante, en el mismo orden entre ellas.

alter table mochila_cola add column if not exists paso_turno_para date;   -- fecha de entrega del turno que pasó

-- Siguiente que espera y no ha pasado el turno de ese día
create or replace function mochila_siguiente_para(p_fecha date)
returns uuid language sql stable security definer set search_path = public as $$
  select id from mochila_cola
  where estado = 'espera' and (p_fecha is null or paso_turno_para is distinct from p_fecha)
  order by posicion limit 1;
$$;
revoke all on function mochila_siguiente_para(date) from public, anon, authenticated;

-- «Esperar una semana más»: cambia el puesto con la siguiente que no lo ha pasado ya.
-- Si detrás no hay nadie, o solo familias que ya lo han pasado, esta semana no se la lleva nadie.
create or replace function mochila_esperar_semana()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; s mochila_cola;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found or e.estado <> 'asignada' then
    raise exception 'Ahora mismo no tenéis turno para la mochila.';
  end if;
  select * into s from mochila_cola
  where estado = 'espera' and posicion > e.posicion
    and (e.fecha_entrega is null or paso_turno_para is distinct from e.fecha_entrega)
  order by posicion limit 1;
  set constraints mochila_cola_posicion_unica deferred;
  if not found then
    -- Detrás no queda nadie, o solo familias que ya han pasado este turno: esta semana
    -- no se la lleva nadie. Esta familia vuelve a esperar detrás de ellas (que mantienen su orden).
    update mochila_cola set posicion = posicion - 1 where estado = 'espera' and posicion > e.posicion;
    update mochila_cola set posicion = (select coalesce(max(posicion), 0) + 1 from mochila_cola where id <> e.id), estado = 'espera', notificado_en = null,
      paso_turno_para = e.fecha_entrega, fecha_entrega = null, fecha_devolucion_prevista = null where id = e.id;
    return null;
  end if;
  update mochila_cola set posicion = s.posicion, estado = 'espera', notificado_en = null,
    paso_turno_para = e.fecha_entrega,
    fecha_entrega = null, fecha_devolucion_prevista = null where id = e.id;
  update mochila_cola set posicion = e.posicion, estado = 'asignada', notificado_en = now(),
    fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = s.id;
  return s.id;
end;
$$;
grant execute on function mochila_esperar_semana() to authenticated;

-- Desapuntarse con el turno: pasa a la siguiente que no lo ha pasado ya
create or replace function mochila_desapuntarse()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where socio_id = mi_socio_id();
  if not found then raise exception 'No estáis en la lista de la mochila.'; end if;
  if e.estado = 'la_tiene' then
    raise exception 'Tenéis la mochila en casa: devolvedla a la Junta antes de desapuntaros.';
  end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  if e.estado in ('asignada', 'aceptada') then
    v_sig := mochila_siguiente_para(e.fecha_entrega);
    if v_sig is not null then
      update mochila_cola set estado = 'asignada', notificado_en = now(),
        fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = v_sig;
    end if;
  end if;
  return v_sig;
end;
$$;
grant execute on function mochila_desapuntarse() to authenticated;

-- 24 h sin contestar: sale de la lista y el turno pasa a la siguiente que no lo ha pasado ya
create or replace function mochila_caducar_turno()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; v_sig uuid;
begin
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'asignada' and notificado_en < now() - interval '24 hours';
  if not found then return null; end if;
  delete from mochila_cola where id = e.id;
  perform mochila_compactar();
  v_sig := mochila_siguiente_para(e.fecha_entrega);
  if v_sig is not null then
    update mochila_cola set estado = 'asignada', notificado_en = now(),
      fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = v_sig;
  end if;
  return v_sig;
end;
$$;
revoke all on function mochila_caducar_turno() from public, anon, authenticated;

-- La cuenta principal (superadmin) pasa el turno de la familia que lo tiene (sin aceptar) a la siguiente,
-- igual que si la familia pulsara «Esperar una semana más»
create or replace function mochila_admin_pasar_turno()
returns uuid language plpgsql security definer set search_path = public as $$
declare e mochila_cola; s mochila_cola;
begin
  if not es_admin_principal() then raise exception 'Solo la cuenta principal (superadmin) puede hacer esto.'; end if;
  lock table mochila_cola in share row exclusive mode;
  select * into e from mochila_cola where estado = 'asignada';
  if not found then raise exception 'Ahora mismo ninguna familia tiene el turno sin aceptar.'; end if;
  select * into s from mochila_cola
  where estado = 'espera' and posicion > e.posicion
    and (e.fecha_entrega is null or paso_turno_para is distinct from e.fecha_entrega)
  order by posicion limit 1;
  set constraints mochila_cola_posicion_unica deferred;
  if not found then
    update mochila_cola set posicion = posicion - 1 where estado = 'espera' and posicion > e.posicion;
    update mochila_cola set posicion = (select coalesce(max(posicion), 0) + 1 from mochila_cola where id <> e.id), estado = 'espera', notificado_en = null,
      paso_turno_para = e.fecha_entrega, fecha_entrega = null, fecha_devolucion_prevista = null where id = e.id;
    return null;
  end if;
  update mochila_cola set posicion = s.posicion, estado = 'espera', notificado_en = null,
    paso_turno_para = e.fecha_entrega,
    fecha_entrega = null, fecha_devolucion_prevista = null where id = e.id;
  update mochila_cola set posicion = e.posicion, estado = 'asignada', notificado_en = now(),
    fecha_entrega = e.fecha_entrega, fecha_devolucion_prevista = e.fecha_devolucion_prevista where id = s.id;
  return s.id;
end;
$$;
revoke all on function mochila_admin_pasar_turno() from public, anon;
grant execute on function mochila_admin_pasar_turno() to authenticated;


-- ============================================================
-- Eventos: la cuenta principal (superadmin) apunta gratis a una persona
-- (p. ej. el hermano pequeño de una familia socia que aún no va al colegio):
-- se apunta como persona no socia de esa familia, pero no paga.
alter table evento_inscripciones add column if not exists gratis_junta boolean not null default false;

-- Solo la cuenta principal puede poner o quitar «gratis»
create or replace function proteger_gratis_junta() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or es_admin_principal() then return new; end if;   -- servidor o superadmin
  if tg_op = 'INSERT' and new.gratis_junta then
    raise exception 'Solo la cuenta principal puede apuntar gratis.';
  end if;
  if tg_op = 'UPDATE' and new.gratis_junta is distinct from old.gratis_junta then
    raise exception 'Solo la cuenta principal puede apuntar gratis.';
  end if;
  return new;
end;
$$;
drop trigger if exists evento_inscripciones_gratis_junta on evento_inscripciones;
create trigger evento_inscripciones_gratis_junta before insert or update on evento_inscripciones
  for each row execute function proteger_gratis_junta();


-- ============================================================
-- «Ver la web como esta familia» (solo superadmin): la función de Netlify
-- vista-familia da un pase de una hora con la identidad de un adulto de la
-- familia y la marca vista_previa. Con esa marca, la base de datos solo deja
-- MIRAR: cualquier cambio falla (transacción de solo lectura) y no se pueden
-- subir ni borrar archivos.

create or replace function public.vista_previa_solo_lectura()
returns void language plpgsql as $$
begin
  if coalesce((nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'vista_previa')::boolean, false) then
    set transaction read only;
  end if;
end;
$$;
grant execute on function public.vista_previa_solo_lectura() to anon, authenticated;

-- PostgREST la ejecuta antes de cada petición
alter role authenticator set pgrst.db_pre_request = 'public.vista_previa_solo_lectura';

-- Archivos (Storage): con la marca no se sube, cambia ni borra nada
drop policy if exists "vista previa no sube archivos" on storage.objects;
create policy "vista previa no sube archivos" on storage.objects as restrictive for insert to authenticated
  with check (coalesce((auth.jwt() ->> 'vista_previa')::boolean, false) = false);
drop policy if exists "vista previa no cambia archivos" on storage.objects;
create policy "vista previa no cambia archivos" on storage.objects as restrictive for update to authenticated
  using (coalesce((auth.jwt() ->> 'vista_previa')::boolean, false) = false);
drop policy if exists "vista previa no borra archivos" on storage.objects;
create policy "vista previa no borra archivos" on storage.objects as restrictive for delete to authenticated
  using (coalesce((auth.jwt() ->> 'vista_previa')::boolean, false) = false);


-- ============================================================
-- Chocolatada: pantalla oculta para los trabajadores del Colegio (trabajadores.html,
-- a la que solo se llega con el enlace). El trabajador o trabajadora se apunta gratis
-- con nombre y apellidos, email (obligatorio) y teléfono (opcional), y puede invitar
-- a familiares, que pagan el precio de invitado (transferencia y justificante).
-- Se apuntan con las mismas fechas que los socios y cuentan para el aforo.

-- El evento que usa la pantalla (casilla en el evento)
alter table eventos add column if not exists pantalla_trabajadores boolean not null default false;

-- 'trabajador' = el trabajador o trabajadora; 'familiar' = familiar que invita
alter table evento_inscripciones add column if not exists trabajador text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'evento_inscripciones_trabajador_check') then
    alter table evento_inscripciones add constraint evento_inscripciones_trabajador_check
      check (trabajador is null or (trabajador in ('trabajador', 'familiar') and tipo_miembro = 'publico'));
  end if;
end $$;

-- Validación de inscripciones: los trabajadores y sus familiares, con las fechas de los socios
create or replace function eventos_validar_inscripcion()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  ev eventos%rowtype;
  act evento_actividades%rowtype;
  ocupadas integer;
  ahora timestamptz := now();
  es_admin boolean := coalesce(is_admin(), false);
  v_nac date;
  v_edad integer;
begin
  -- Bloquea el evento: dos familias a la vez no pueden pasarse del aforo
  select * into ev from eventos where id = new.evento_id for update;
  if not found then raise exception 'El evento no existe.'; end if;

  if not es_admin then
    if not ev.activo then raise exception 'Este evento ya no está disponible.'; end if;
    if ev.sin_inscripcion or ev.usa_concurso_texto then
      raise exception 'Este evento no tiene inscripción.';
    end if;
    if ev.sorteo_realizado then raise exception 'El sorteo de este evento ya se hizo.'; end if;
    if ev.fecha_cierre_inscripcion is not null and ahora >= ev.fecha_cierre_inscripcion then
      raise exception 'El plazo de inscripción está cerrado.';
    end if;
    -- Trabajadores del Colegio y sus familiares (pantalla de trabajadores): mismas fechas que los socios
    if new.tipo_miembro = 'publico' and new.trabajador is not null then
      if not ev.pantalla_trabajadores then raise exception 'Este evento no tiene inscripción de trabajadores del Colegio.'; end if;
      if ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
        raise exception 'La inscripción todavía no está abierta.';
      end if;
    elsif new.tipo_miembro = 'publico' then
      if not ev.abierto_no_socios then raise exception 'Este evento no está abierto a no socios.'; end if;
      if ev.fecha_apertura_no_socios is not null and ahora < ev.fecha_apertura_no_socios then
        raise exception 'La inscripción para no socios todavía no está abierta.';
      end if;
      if ev.publico_solo_actividades and new.actividad_id is null then
        raise exception 'Los no socios solo pueden apuntarse a las actividades.';
      end if;
      if new.es_voluntario then raise exception 'Solo los socios pueden apuntarse como voluntarios.'; end if;
      -- Alumno externo: su curso tiene que estar entre los permitidos
      if ev.tipo_elegibilidad = 'alumnos' and ev.elegibilidad_modo = 'curso'
         and ev.cursos_permitidos is not null and jsonb_array_length(ev.cursos_permitidos) > 0 then
        if not exists (select 1 from jsonb_array_elements(ev.cursos_permitidos) c
                       where c->>'etapa' = new.alumno_etapa and c->>'curso' = new.alumno_curso) then
          raise exception 'Este taller no es para el curso indicado.';
        end if;
      end if;
    elsif ev.fecha_apertura_socios is not null and ahora < ev.fecha_apertura_socios then
      raise exception 'La inscripción todavía no está abierta.';
    end if;
  end if;

  -- La familia tiene que tener los datos confirmados (etapa, curso y aula): también
  -- cuando apunta la Junta (plazas reservadas, «Apuntar» desde el panel)
  if new.tipo_miembro in ('adulto', 'alumno') and new.socio_id is not null
     and (select datos_revisados_en from socios where id = new.socio_id) is null then
    if es_admin then
      raise exception 'Esta familia no tiene los datos confirmados: no puede participar en eventos hasta que los confirme (Listados → Datos sin confirmar).';
    end if;
    raise exception 'Antes de apuntaros a eventos, revisad los datos de vuestra familia en Mis datos (etapa, curso y aula de cada alumno).';
  end if;

  -- Eventos por edad (p. ej. la Cabalgata): edad el día del evento
  if new.tipo_miembro = 'alumno' and not new.es_voluntario and new.actividad_id is null and ev.elegibilidad_modo = 'edad' then
    select fecha_nacimiento into v_nac from alumnos where id = new.alumno_id;
    if v_nac is null then
      raise exception 'Falta la fecha de nacimiento de este alumno o alumna: añadidla en Mis datos.';
    end if;
    v_edad := date_part('year', age(coalesce(ev.fecha::date, current_date), v_nac));
    if (ev.edad_min is not null and v_edad < ev.edad_min) or (ev.edad_max is not null and v_edad > ev.edad_max) then
      raise exception 'Este evento es para alumnos de % a % años.', coalesce(ev.edad_min, 0), coalesce(ev.edad_max, 99);
    end if;
  end if;

  -- Misma persona apuntada dos veces a lo mismo
  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id
      and i.actividad_id is not distinct from new.actividad_id
      and i.es_voluntario = new.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Ya está apuntado/a.';
  end if;

  if new.es_voluntario then
    if ev.voluntariado_modo = 'no' then raise exception 'Este evento no busca voluntarios.'; end if;
    if new.tipo_miembro = 'alumno' and ev.voluntariado_modo <> 'adultos_y_ninos' then
      raise exception 'En este evento solo pueden ser voluntarios los adultos.';
    end if;
    -- Quien está apuntado al evento no puede ser voluntario (y al revés)
    if exists (
      select 1 from evento_inscripciones i where i.evento_id = new.evento_id and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Ya está apuntado/a al evento: no puede ser también voluntario/a.';
    end if;
    return new;   -- los voluntarios no ocupan plaza
  end if;

  if new.tipo_miembro in ('adulto', 'alumno') and exists (
    select 1 from evento_inscripciones i where i.evento_id = new.evento_id and i.es_voluntario
      and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
        or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
  ) then
    raise exception 'Está apuntado/a como voluntario/a: no puede apuntarse también al evento.';
  end if;

  -- Visita al comedor: como mucho un adulto por familia
  if ev.plantilla = 'comedor' and new.actividad_id is null and new.socio_id is not null and exists (
    select 1 from evento_inscripciones i
    where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null and not i.es_voluntario
  ) then
    raise exception 'Ya hay un adulto de vuestra familia apuntado: solo puede ir uno por familia.';
  end if;

  if new.actividad_id is not null then
    select * into act from evento_actividades where id = new.actividad_id and evento_id = new.evento_id for update;
    if not found then raise exception 'Esa actividad no es de este evento.'; end if;
    -- Para una subactividad hay que estar apuntado antes al evento principal
    if new.tipo_miembro in ('adulto', 'alumno') and not exists (
      select 1 from evento_inscripciones i
      where i.evento_id = new.evento_id and i.actividad_id is null and not i.es_voluntario
        and ((new.tipo_miembro = 'adulto' and i.adulto_id = new.adulto_id)
          or (new.tipo_miembro = 'alumno' and i.alumno_id = new.alumno_id))
    ) then
      raise exception 'Primero hay que apuntarse al evento principal.';
    end if;
    if act.aforo is not null then
      select count(*) into ocupadas from evento_inscripciones
        where actividad_id = new.actividad_id and not es_voluntario;
      if ocupadas >= act.aforo then raise exception 'La actividad «%» está completa.', act.nombre; end if;
    end if;
    return new;
  end if;

  -- Evento principal: aforo (en los de sorteo no, se reparte al sortear)
  -- (por parejas, como la Cabalgata: cada plaza es un alumno/a con su adulto, y solo cuentan los alumnos/as)
  if ev.metodo_asignacion = 'aforo' and ev.aforo_total is not null
     and (not ev.requiere_pareja_adulto_alumno or new.tipo_miembro = 'alumno') then
    select count(*) into ocupadas from evento_inscripciones
      where evento_id = new.evento_id and actividad_id is null and not es_voluntario
        and (not ev.requiere_pareja_adulto_alumno or (tipo_miembro = 'alumno' and estado <> 'no_ganador'));
    if ocupadas >= ev.aforo_total then raise exception 'El evento está completo.'; end if;
  end if;

  -- Alumnos sin ningún adulto de su familia: tienen que ir con un adulto
  -- socio de otra familia que ya esté apuntado a este evento
  if ev.alumnos_requieren_adulto and new.tipo_miembro = 'alumno'
     and not exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.socio_id = new.socio_id and i.actividad_id is null
         and i.tipo_miembro = 'adulto'   -- vale si el adulto va al evento o es voluntario/a
     )
     and not (new.responsable_adulto_id is not null and exists (
       select 1 from evento_inscripciones i
       where i.evento_id = new.evento_id and i.actividad_id is null and i.tipo_miembro = 'adulto'
         and i.adulto_id = new.responsable_adulto_id
     )) then
    raise exception 'Apunta antes a un adulto de la familia, o indica el adulto socio de otra familia que le acompaña (tiene que estar apuntado).';
  end if;

  if ev.pide_alergias and new.tipo_miembro <> 'publico' and new.tiene_alergias is null then
    raise exception 'Indica si tiene alergias.';
  end if;
  return new;
end;
$$;


-- Inscripción desde la pantalla de trabajadores (sin cuenta)
--   p_datos: { nombre, email, telefono, soy_trabajador, tiene_alergias, alergias }
--   p_familiares: [{ nombre, apellidos, edad, tiene_alergias, alergias }, ...]
-- Devuelve { grupo, familiares: [ids] } (los ids, para el justificante del pago)
create or replace function evento_inscribir_trabajador(p_evento_id uuid, p_datos jsonb, p_familiares jsonb default '[]')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  e eventos;
  v_grupo uuid := gen_random_uuid();
  v_nombre text := btrim(coalesce(p_datos->>'nombre', ''));
  v_email text := lower(btrim(coalesce(p_datos->>'email', '')));
  v_tel text := nullif(btrim(coalesce(p_datos->>'telefono', '')), '');
  f jsonb;
  v_id uuid;
  v_ids uuid[] := '{}';
  k integer := 0;
begin
  select * into e from eventos where id = p_evento_id;
  if not found or not e.pantalla_trabajadores then raise exception 'Este evento no tiene inscripción de trabajadores del Colegio.'; end if;
  if (p_datos->>'soy_trabajador')::boolean is not true then
    raise exception 'Marca la casilla «Soy trabajador o trabajadora del Colegio Juan de Valdés».';
  end if;
  if v_nombre = '' then raise exception 'Escribe tu nombre y apellidos completos.'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Revisa el email.'; end if;
  if e.pide_alergias and (p_datos->>'tiene_alergias') is null then raise exception 'Indica si tienes alergias.'; end if;
  if (p_datos->>'tiene_alergias')::boolean and nullif(btrim(coalesce(p_datos->>'alergias', '')), '') is null then
    raise exception 'Escribe qué alergias tienes.';
  end if;

  insert into evento_inscripciones (evento_id, tipo_miembro, trabajador, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
    nombre_invitado, tiene_alergias, alergias)
  values (p_evento_id, 'publico', 'trabajador', v_grupo, v_nombre, v_email, v_tel,
    v_nombre, (p_datos->>'tiene_alergias')::boolean, nullif(btrim(coalesce(p_datos->>'alergias', '')), ''));

  for f in select * from jsonb_array_elements(coalesce(p_familiares, '[]'::jsonb)) loop
    k := k + 1;
    if nullif(btrim(coalesce(f->>'nombre', '')), '') is null or nullif(btrim(coalesce(f->>'apellidos', '')), '') is null then
      raise exception 'Familiar %: faltan el nombre o los apellidos.', k;
    end if;
    if nullif(f->>'edad', '') is null then raise exception 'Familiar %: escribe la edad.', k; end if;
    if e.pide_alergias and (f->>'tiene_alergias') is null then raise exception 'Familiar %: indica si tiene alergias.', k; end if;
    if (f->>'tiene_alergias')::boolean and nullif(btrim(coalesce(f->>'alergias', '')), '') is null then
      raise exception 'Familiar %: escribe qué alergias tiene.', k;
    end if;
    insert into evento_inscripciones (evento_id, tipo_miembro, trabajador, grupo_id, nombre_contacto, email_contacto, telefono_contacto,
      nombre_invitado, apellidos_invitado, edad, tiene_alergias, alergias)
    values (p_evento_id, 'publico', 'familiar', v_grupo, v_nombre, v_email, v_tel,
      btrim(f->>'nombre'), btrim(f->>'apellidos'), (f->>'edad')::integer, (f->>'tiene_alergias')::boolean, nullif(btrim(coalesce(f->>'alergias', '')), ''))
    returning id into v_id;
    v_ids := v_ids || v_id;
  end loop;
  return jsonb_build_object('grupo', v_grupo, 'familiares', to_jsonb(v_ids));
end;
$$;
grant execute on function evento_inscribir_trabajador(uuid, jsonb, jsonb) to anon, authenticated;


-- ============================================================
-- Historial de inscripciones (solo superadmin: Panel → Historial de inscripciones).
-- Apunta, para cada evento: quién se apunta y se desapunta, los cambios de plaza
-- (sorteo, suplentes, la Junta), los cambios de datos de una inscripción, las
-- firmas de documentos, los justificantes de pago y los puestos de la Cabalgata.
-- Lo escribe la base de datos con disparadores; empieza a contar desde que se instala.

create table if not exists evento_registro (
  id uuid primary key default gen_random_uuid(),
  creado_en timestamptz not null default now(),
  evento_id uuid,                 -- sin FK: el evento o la inscripción pueden desaparecer
  inscripcion_id uuid,
  socio_id uuid,
  persona text,
  accion text not null,           -- apunta, desapunta, plaza, datos, documento, pago, puesto
  detalle text not null,
  quien text not null             -- 'familia', 'junta: <nombre>', 'formulario sin cuenta', 'automatico'
);
create index if not exists evento_registro_evento on evento_registro (evento_id, creado_en desc);
alter table evento_registro enable row level security;
drop policy if exists "superadmin ve el historial de inscripciones" on evento_registro;
create policy "superadmin ve el historial de inscripciones" on evento_registro for select using (es_admin_principal());
grant select on evento_registro to authenticated;

-- Quién hace el cambio
create or replace function _registro_quien(p_socio uuid)
returns text language sql stable security definer set search_path = public as $$
  select case
    when auth.uid() is null then 'automatico'
    when is_admin() and (p_socio is null or p_socio is distinct from mi_socio_id()) then
      'junta: ' || coalesce((select btrim(nombre || ' ' || coalesce(apellidos, '')) from adultos where id = auth.uid()), '')
    else 'familia' end;
$$;

create or replace function _registro_familia(p_socio uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when p_socio is null then null else
    (select coalesce('socio nº ' || s.numero_socio_completo, 'familia socia') from socios s where s.id = p_socio) end;
$$;

-- Inscripciones
create or replace function evento_registro_inscripciones()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  i evento_inscripciones := coalesce(new, old);
  v_quien text;
  v_persona text;
  v_que text;
  v_fam text;
  v_cambios text[];
  k text;
  v_nombres jsonb := '{"tiene_alergias":"alergias (sí/no)","alergias":"alergias","responsable_adulto_id":"adulto responsable","edad":"edad","alumno_aula":"aula","nombre_invitado":"nombre","apellidos_invitado":"apellidos","nombre_contacto":"nombre de contacto","email_contacto":"email","telefono_contacto":"teléfono","dni_invitado":"DNI","observaciones":"observaciones","adulto_id":"adulto","alumno_id":"alumno o alumna","alumno_nombre":"nombre del alumno o alumna","alumno_curso":"curso","actividad_id":"actividad","es_voluntario":"voluntario","gratis_junta":"gratis (Junta)","asistencia":"asistencia","confirmar_hasta":"plazo para confirmar"}';
begin
  v_quien := _registro_quien(i.socio_id);
  if v_quien = 'automatico' and tg_op = 'INSERT' and i.socio_id is null then v_quien := 'formulario sin cuenta'; end if;
  v_persona := btrim(coalesce(_nombre_inscrito(i), ''));
  v_fam := _registro_familia(i.socio_id);
  v_que := case when i.es_voluntario then ' como voluntario' when i.actividad_id is not null then ' a una actividad'
                when i.trabajador = 'trabajador' then ' (trabajador del Colegio)' when i.trabajador = 'familiar' then ' (familiar de trabajador)'
                when i.gratis_junta then ' (gratis, por la Junta)' else '' end;

  if tg_op = 'INSERT' then
    insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
    values (i.evento_id, i.id, i.socio_id, v_persona, 'apunta', 'Se apunta' || v_que || coalesce(' (' || v_fam || ')', '') || '.', v_quien);
  elsif tg_op = 'DELETE' then
    insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
    values (i.evento_id, i.id, i.socio_id, v_persona, 'desapunta',
      case when v_quien like 'junta:%' then 'La Junta borra la inscripción' else 'Se desapunta' end
      || case when old.estado = 'ganador' then ' (tenía plaza)' when old.suplente_orden is not null then ' (era suplente nº ' || old.suplente_orden || ')' else '' end
      || coalesce(' (' || v_fam || ')', '') || '.', v_quien);
  else
    -- Plaza: estado del sorteo y suplentes
    if new.estado is distinct from old.estado or new.suplente_orden is distinct from old.suplente_orden then
      insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
      values (i.evento_id, i.id, i.socio_id, v_persona, 'plaza',
        case
          when new.estado = 'ganador' and old.estado = 'no_ganador' and old.suplente_orden is not null then 'Entra con plaza (era suplente nº ' || old.suplente_orden || ').'
          when new.estado = 'ganador' then 'Tiene plaza.'
          when new.estado = 'no_ganador' and new.suplente_orden is not null then 'Suplente nº ' || new.suplente_orden || '.'
          when new.estado = 'no_ganador' then 'Sin plaza.'
          when new.estado = 'pendiente' then 'Vuelve a «pendiente» (sorteo deshecho).'
          else 'Estado: ' || coalesce(new.estado, '') || '.' end
        || case when old.estado = 'ganador' and new.estado <> 'ganador' then ' Pierde la plaza.' else '' end, v_quien);
    end if;
    -- Datos que cambian
    select array_agg(coalesce(v_nombres ->> d.key, d.key) order by d.key) into v_cambios
    from jsonb_each(to_jsonb(new)) d
    where d.key not in ('estado', 'suplente_orden', 'promovido_en', 'asistencia_en', 'created_at', 'updated_at', 'grupo_id', 'id', 'evento_id', 'socio_id')
      and d.value is distinct from (to_jsonb(old) -> d.key);
    if v_cambios is not null then
      insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
      values (i.evento_id, i.id, i.socio_id, v_persona, 'datos', 'Cambia: ' || array_to_string(v_cambios, ', ') || '.', v_quien);
    end if;
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists evento_inscripciones_registro on evento_inscripciones;
create trigger evento_inscripciones_registro after insert or update or delete on evento_inscripciones
  for each row execute function evento_registro_inscripciones();

-- Documentos firmados
create or replace function evento_registro_documentos()
returns trigger language plpgsql security definer set search_path = public as $$
declare r documentos_evento_respuestas := coalesce(new, old); d documentos_evento; v_persona text;
begin
  select * into d from documentos_evento where id = r.documento_evento_id;
  if d.evento_id is null then return coalesce(new, old); end if;
  v_persona := coalesce((select btrim(nombre || ' ' || coalesce(apellidos, '')) from alumnos where id = r.alumno_id),
                        (select btrim(nombre || ' ' || coalesce(apellidos, '')) from adultos where id = r.adulto_id),
                        (select _nombre_inscrito(i) from evento_inscripciones i where i.id = r.evento_inscripcion_id));
  insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
  values (d.evento_id, r.evento_inscripcion_id, r.socio_id, v_persona, 'documento',
    case when tg_op = 'INSERT' then 'Firma el documento «' else 'Se borra la firma del documento «' end || d.titulo || '».',
    _registro_quien(r.socio_id));
  return coalesce(new, old);
end;
$$;
drop trigger if exists documentos_evento_respuestas_registro on documentos_evento_respuestas;
create trigger documentos_evento_respuestas_registro after insert or delete on documentos_evento_respuestas
  for each row execute function evento_registro_documentos();

-- Justificantes de pago de eventos
create or replace function evento_registro_pagos()
returns trigger language plpgsql security definer set search_path = public as $$
declare c comprobantes_pago := coalesce(new, old); i evento_inscripciones; v_det text;
begin
  if c.evento_inscripcion_id is null then return coalesce(new, old); end if;
  select * into i from evento_inscripciones where id = c.evento_inscripcion_id;
  if i.id is null then return coalesce(new, old); end if;   -- la inscripción ya se ha borrado (queda en su «desapunta»)
  v_det := case
    when tg_op = 'INSERT' then 'Sube el justificante' || coalesce(' (' || c.importe || ' €)', '') || '.'
    when tg_op = 'DELETE' then 'Se borra el justificante.'
    when new.verificado and not old.verificado then 'La Junta da el pago por bueno.'
    when old.verificado and not new.verificado then 'La Junta quita el «pagado».'
    else null end;
  if v_det is not null then
    insert into evento_registro (evento_id, inscripcion_id, socio_id, persona, accion, detalle, quien)
    values (i.evento_id, c.evento_inscripcion_id, coalesce(c.socio_id, i.socio_id), btrim(coalesce(_nombre_inscrito(i), '')),
      'pago', (case when c.tipo = 'disfraz_evento' then 'Vestuario: ' else '' end) || v_det,
      case when _registro_quien(c.socio_id) = 'automatico' and tg_op = 'INSERT' then 'formulario sin cuenta' else _registro_quien(c.socio_id) end);
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists comprobantes_pago_registro_eventos on comprobantes_pago;
create trigger comprobantes_pago_registro_eventos after insert or update or delete on comprobantes_pago
  for each row execute function evento_registro_pagos();

-- Puestos de la Cabalgata (Rey, pajes…)
create or replace function evento_registro_puestos()
returns trigger language plpgsql security definer set search_path = public as $$
declare p evento_postulaciones := coalesce(new, old); v_det text; v_persona text;
begin
  v_persona := (select btrim(nombre || ' ' || coalesce(apellidos, '')) from adultos where id = p.adulto_id);
  v_det := case
    when tg_op = 'INSERT' then 'Se postula como ' || p.puesto || '.'
    when tg_op = 'DELETE' then 'Retira la postulación de ' || p.puesto || '.'
    when new.estado is distinct from old.estado then
      case when new.estado = 'elegido' then 'Elegido como ' || p.puesto || '.' else 'Deja de estar elegido como ' || p.puesto || '.' end
    when to_jsonb(new) ->> 'suplente_orden' is distinct from to_jsonb(old) ->> 'suplente_orden' and to_jsonb(new) ->> 'suplente_orden' is not null then
      'Suplente nº ' || (to_jsonb(new) ->> 'suplente_orden') || ' de ' || p.puesto || '.'
    when new.puesto is distinct from old.puesto then 'Cambia de puesto: de ' || old.puesto || ' a ' || new.puesto || '.'
    else null end;
  if v_det is not null then
    insert into evento_registro (evento_id, socio_id, persona, accion, detalle, quien)
    values (p.evento_id, p.socio_id, v_persona, 'puesto', v_det, _registro_quien(p.socio_id));
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists evento_postulaciones_registro on evento_postulaciones;
create trigger evento_postulaciones_registro after insert or update or delete on evento_postulaciones
  for each row execute function evento_registro_puestos();

