-- Vistas, funciones, triggers, procedimientos e índices adicionales.
-- Se cargan después de los datos de prueba.

BEGIN;

-- Índices

-- Cola del supervisor: entregas por estado y fecha de llegada (RF-21).
CREATE INDEX ix_entrega_estado_fecha ON tbl_entrega USING btree (estado_entrega, fecha_envio);

-- Notificaciones de cada usuario, leídas o no (RF-23).
CREATE INDEX ix_notificacion_destino ON tbl_notificacion USING btree (id_usuario_destino, fecha_lectura);


-- Funciones

-- Primera respuesta estimada: 24 horas después del envío (RF-19).
CREATE FUNCTION fn_respuesta_estimada(p_fecha_envio timestamp without time zone)
RETURNS timestamp without time zone
LANGUAGE sql IMMUTABLE AS $$
    SELECT p_fecha_envio + interval '24 hours';
$$;

-- Estado de la entrega como texto para el usuario (RNF-08).
CREATE FUNCTION fn_texto_estado(p_estado character varying)
RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_estado
        WHEN 'pendiente' THEN 'Pendiente de revisión'
        WHEN 'en_revision' THEN 'En revisión por el supervisor'
        WHEN 'con_correcciones' THEN 'Con correcciones'
        WHEN 'aprobada' THEN 'Aprobada'
        WHEN 'rechazada' THEN 'Rechazada'
        ELSE p_estado
    END;
$$;

-- Versión vigente de un proyecto: su última entrega aprobada (RF-08, RN-03).
CREATE FUNCTION fn_version_vigente(p_id_proyecto integer)
RETURNS integer
LANGUAGE sql STABLE AS $$
    SELECT id_entrega
    FROM tbl_entrega
    WHERE id_proyecto = p_id_proyecto
      AND estado_entrega = 'aprobada'
    ORDER BY fecha_revision DESC, id_entrega DESC
    LIMIT 1;
$$;

-- Búsqueda en el catálogo ordenada por relevancia (RF-01).
-- Pesa más una coincidencia en el título que en las palabras clave, el autor o el resumen.
CREATE FUNCTION fn_buscar_trabajos(p_texto text)
RETURNS TABLE (id_proyecto integer, titulo character varying, anio integer, relevancia integer)
LANGUAGE sql STABLE AS $$
    WITH patron AS (
        SELECT '%' || trim(p_texto) || '%' AS valor
    ), puntos AS (
        SELECT
            p.id_proyecto,
            p.titulo,
            p.anio,
            (CASE WHEN p.titulo ILIKE pt.valor THEN 3 ELSE 0 END)
          + (CASE WHEN EXISTS (SELECT 1 FROM tbl_proyecto_etiqueta pe
                                 JOIN tbl_etiquetas e ON e.id_etiqueta = pe.id_etiqueta
                                WHERE pe.id_proyecto = p.id_proyecto AND e.nombre ILIKE pt.valor) THEN 2 ELSE 0 END)
          + (CASE WHEN EXISTS (SELECT 1 FROM tbl_proyecto_autor pa
                                 JOIN tbl_autor a ON a.id_autor = pa.id_autor
                                WHERE pa.id_proyecto = p.id_proyecto
                                  AND (a.nombres || ' ' || a.apellidos) ILIKE pt.valor) THEN 2 ELSE 0 END)
          + (CASE WHEN p.resumen ILIKE pt.valor THEN 1 ELSE 0 END) AS relevancia
        FROM tbl_proyecto p
        CROSS JOIN patron pt
        WHERE p.estado_publicacion = 'publicado'
          AND p.estado_autorizacion = 'autorizado'
    )
    SELECT id_proyecto, titulo, anio, relevancia
    FROM puntos
    WHERE relevancia > 0
    ORDER BY relevancia DESC, anio DESC, id_proyecto;
$$;


-- Vistas

-- Entregas que esperan al supervisor, de la más antigua a la más reciente (RF-21).
CREATE VIEW vw_entregas_pendientes AS
SELECT
    e.id_entrega,
    e.id_proyecto,
    p.titulo,
    u.nombres || ' ' || u.apellidos AS solicitante,
    fn_texto_estado(e.estado_entrega) AS estado,
    e.fecha_envio,
    round(extract(epoch FROM (now() AT TIME ZONE 'UTC' - e.fecha_envio)) / 3600)::integer AS horas_espera
FROM tbl_entrega e
JOIN tbl_proyecto p ON p.id_proyecto = e.id_proyecto
JOIN tbl_usuario u ON u.id_usuario = e.id_usuario_envia
WHERE e.estado_entrega IN ('pendiente', 'en_revision')
ORDER BY e.fecha_envio, e.id_entrega;

-- Seguimiento de cada entrega con su estado, fechas y respuesta estimada (RF-19).
CREATE VIEW vw_seguimiento_entregas AS
SELECT
    e.id_entrega,
    e.id_proyecto,
    p.titulo,
    e.id_usuario_envia,
    fn_texto_estado(e.estado_entrega) AS estado,
    e.fecha_envio,
    e.fecha_revision,
    fn_respuesta_estimada(e.fecha_envio) AS respuesta_estimada,
    r.nombres || ' ' || r.apellidos AS supervisor
FROM tbl_entrega e
JOIN tbl_proyecto p ON p.id_proyecto = e.id_proyecto
LEFT JOIN tbl_usuario r ON r.id_usuario = e.id_usuario_revisa;

-- Materiales que se pueden abrir desde el catálogo (RF-05, RF-11).
-- Solo los autorizados de la versión vigente de un trabajo publicado.
CREATE VIEW vw_recursos_autorizados AS
SELECT
    p.id_proyecto,
    p.titulo,
    r.id_recurso,
    tr.nombre AS tipo,
    r.nombre,
    r.ubicacion
FROM tbl_proyecto p
JOIN tbl_recurso r ON r.id_entrega = fn_version_vigente(p.id_proyecto)
JOIN tbl_tipo_recurso tr ON tr.id_tipo_recurso = r.id_tipo_recurso
WHERE p.estado_publicacion = 'publicado'
  AND p.estado_autorizacion = 'autorizado'
  AND r.difusion_autorizada;

-- Acciones registradas sobre cada proyecto y quién las hizo (RF-09, RNF-07).
CREATE VIEW vw_historial_proyecto AS
SELECT
    h.id_historial,
    h.id_proyecto,
    p.titulo,
    h.fecha_accion,
    h.accion,
    u.nombres || ' ' || u.apellidos AS usuario,
    h.detalle
FROM tbl_historial h
JOIN tbl_proyecto p ON p.id_proyecto = h.id_proyecto
JOIN tbl_usuario u ON u.id_usuario = h.id_usuario;


-- Triggers

-- Un proyecto tiene como máximo tres asesores (RF-16).
-- Se revisa al confirmar la transacción, para permitir reemplazar asesores.
CREATE FUNCTION fn_max_tres_asesores() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM tbl_proyecto_docente WHERE id_proyecto = NEW.id_proyecto) > 3 THEN
        RAISE EXCEPTION 'El proyecto % no puede tener más de tres asesores.', NEW.id_proyecto;
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER trg_max_tres_asesores
    AFTER INSERT ON tbl_proyecto_docente
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_max_tres_asesores();

-- Un proyecto tiene como máximo diez palabras clave (RNF-10).
CREATE FUNCTION fn_max_diez_palabras() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM tbl_proyecto_etiqueta WHERE id_proyecto = NEW.id_proyecto) > 10 THEN
        RAISE EXCEPTION 'El proyecto % no puede tener más de diez palabras clave.', NEW.id_proyecto;
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER trg_max_diez_palabras
    AFTER INSERT ON tbl_proyecto_etiqueta
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_max_diez_palabras();

-- Un supervisor no puede enviar proyectos (RN-06, C-42).
CREATE FUNCTION fn_supervisor_no_envia() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM tbl_usuario_rol ur JOIN tbl_rol r ON r.id_rol = ur.id_rol
                WHERE ur.id_usuario = NEW.id_usuario_envia AND r.nombre_rol = 'supervisor') THEN
        RAISE EXCEPTION 'Un supervisor no puede enviar proyectos.';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_supervisor_no_envia
    BEFORE INSERT ON tbl_entrega
    FOR EACH ROW EXECUTE FUNCTION fn_supervisor_no_envia();

-- Cada cambio en un proyecto actualiza su fecha de actualización (RNF-07).
CREATE FUNCTION fn_fecha_actualizacion() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.fecha_actualizacion := GREATEST(now() AT TIME ZONE 'UTC', NEW.fecha_registro);
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_fecha_actualizacion
    BEFORE UPDATE ON tbl_proyecto
    FOR EACH ROW EXECUTE FUNCTION fn_fecha_actualizacion();


-- Procedimientos

-- El supervisor empieza a revisar una entrega y se avisa al solicitante (RF-19, C-34).
CREATE PROCEDURE sp_iniciar_revision(p_id_entrega integer, p_id_supervisor integer)
LANGUAGE plpgsql AS $$
DECLARE
    v_estado character varying;
    v_envia integer;
    v_id_proyecto integer;
    v_titulo character varying;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM tbl_usuario_rol ur JOIN tbl_rol r ON r.id_rol = ur.id_rol
                    WHERE ur.id_usuario = p_id_supervisor AND r.nombre_rol = 'supervisor') THEN
        RAISE EXCEPTION 'Solo un supervisor puede revisar entregas.';
    END IF;

    SELECT e.estado_entrega, e.id_usuario_envia, e.id_proyecto, p.titulo
      INTO v_estado, v_envia, v_id_proyecto, v_titulo
      FROM tbl_entrega e
      JOIN tbl_proyecto p ON p.id_proyecto = e.id_proyecto
     WHERE e.id_entrega = p_id_entrega
       FOR UPDATE OF e;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existe la entrega %.', p_id_entrega;
    END IF;
    IF v_estado <> 'pendiente' THEN
        RAISE EXCEPTION 'Esta entrega ya está en revisión o tiene una decisión registrada.';
    END IF;
    IF v_envia = p_id_supervisor THEN
        RAISE EXCEPTION 'No puedes revisar una entrega que enviaste tú.';
    END IF;

    UPDATE tbl_entrega
       SET estado_entrega = 'en_revision',
           id_usuario_revisa = p_id_supervisor
     WHERE id_entrega = p_id_entrega;

    INSERT INTO tbl_historial (id_usuario, id_proyecto, accion, detalle)
    VALUES (p_id_supervisor, v_id_proyecto, 'revisión', 'El supervisor empezó a revisar la entrega.');

    INSERT INTO tbl_notificacion (id_entrega, id_usuario_destino, mensaje)
    VALUES (p_id_entrega, v_envia, 'Tu entrega «' || v_titulo || '» está en revisión.');
END;
$$;

-- Marca como leídas todas las notificaciones de un usuario (RF-23).
CREATE PROCEDURE sp_marcar_notificaciones_leidas(p_id_usuario integer)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE tbl_notificacion
       SET fecha_lectura = GREATEST(now() AT TIME ZONE 'UTC', fecha_envio)
     WHERE id_usuario_destino = p_id_usuario
       AND fecha_lectura IS NULL;
END;
$$;

-- Marca o quita la marca de destacado y guarda el motivo en el historial (RF-13, C-43).
CREATE PROCEDURE sp_destacar_publicacion(p_id_proyecto integer, p_id_usuario integer, p_destacado boolean, p_motivo text)
LANGUAGE plpgsql AS $$
DECLARE
    v_estado character varying;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM tbl_usuario_rol ur JOIN tbl_rol r ON r.id_rol = ur.id_rol
                    WHERE ur.id_usuario = p_id_usuario AND r.nombre_rol = 'supervisor') THEN
        RAISE EXCEPTION 'Solo un supervisor puede destacar una publicación.';
    END IF;

    SELECT estado_publicacion INTO v_estado FROM tbl_proyecto WHERE id_proyecto = p_id_proyecto FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existe el proyecto %.', p_id_proyecto;
    END IF;
    IF p_destacado AND v_estado <> 'publicado' THEN
        RAISE EXCEPTION 'Solo un trabajo publicado puede marcarse como destacado.';
    END IF;
    IF p_destacado AND length(trim(coalesce(p_motivo, ''))) < 10 THEN
        RAISE EXCEPTION 'Explica por qué se destaca con al menos 10 caracteres.';
    END IF;

    UPDATE tbl_proyecto SET es_destacado = p_destacado WHERE id_proyecto = p_id_proyecto;

    INSERT INTO tbl_historial (id_usuario, id_proyecto, accion, detalle)
    VALUES (p_id_usuario, p_id_proyecto, 'destacado',
            CASE WHEN p_destacado THEN trim(p_motivo) ELSE 'Se quitó la marca de destacado.' END);
END;
$$;

COMMIT;
