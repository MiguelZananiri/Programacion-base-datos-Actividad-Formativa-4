/* Único caso: */

SET SERVEROUTPUT ON;

/* En caso de ocurrir un error SQL, lo siguient no detienela 
   ejecución y continúa con las siguientes sentencias */
WHENEVER SQLERROR CONTINUE;

/* 1. FUNCIÓN: calcula multa según cantidad de períodos impagos */
CREATE OR REPLACE FUNCTION fn_calc_multa_pago_cero (
    p_cnt_periodos_impagos IN NUMBER,
    p_valor_uf             IN NUMBER
) RETURN NUMBER
IS
    v_multa NUMBER(10);
BEGIN
    /* Validación mínima del valor UF */
    IF p_valor_uf IS NULL OR p_valor_uf <= 0 THEN
        /* Se retorna NULL para forzar control desde el caller */
        RETURN NULL;
    END IF;

    /* Regla de negocio (condiciones SIEMPRE con IF) */
    IF p_cnt_periodos_impagos = 1 THEN
        v_multa := 2 * p_valor_uf;
    ELSIF p_cnt_periodos_impagos >= 2 THEN
        v_multa := 4 * p_valor_uf;
    ELSE
        /* Si no hay impagos, la multa es 0 */
        v_multa := 0;
    END IF;

    RETURN v_multa;
EXCEPTION
    WHEN OTHERS THEN
        /* En caso de error inesperado, se retorna NULL para que el caller lo gestione */
        RETURN NULL;
END;
/
SHOW ERRORS;

/* 2. PROCEDIMIENTO “INSERTER”: almacena 1 registro en GASTO_COMUN_PAGO_CERO */
CREATE OR REPLACE PROCEDURE sp_ins_gasto_comun_pago_cero (
    p_anno_mes_pcgc             IN  NUMBER,
    p_id_edif                   IN  NUMBER,
    p_nombre_edif               IN  VARCHAR2,
    p_run_adm                   IN  VARCHAR2,
    p_nombre_adm                IN  VARCHAR2,
    p_nro_depto                 IN  NUMBER,
    p_run_resp                  IN  VARCHAR2,
    p_nombre_resp               IN  VARCHAR2,
    p_valor_multa               IN  NUMBER,
    p_observacion               IN  VARCHAR2,
    p_msg                       OUT VARCHAR2
)
IS
BEGIN
    INSERT INTO GASTO_COMUN_PAGO_CERO(
        anno_mes_pcgc,
        id_edif,
        nombre_edif,
        run_administrador,
        nombre_admnistrador,
        nro_depto,
        run_responsable_pago_gc,
        nombre_responsable_pago_gc,
        valor_multa_pago_cero,
        observacion
    ) VALUES (
        p_anno_mes_pcgc,
        p_id_edif,
        p_nombre_edif,
        p_run_adm,
        p_nombre_adm,
        p_nro_depto,
        p_run_resp,
        p_nombre_resp,
        p_valor_multa,
        p_observacion
    );

    p_msg := 'OK: insertado en GASTO_COMUN_PAGO_CERO (edif '||p_id_edif||', depto '||p_nro_depto||').';

EXCEPTION
    WHEN DUP_VAL_ON_INDEX THEN
        p_msg := 'WARN: registro duplicado (PK) en GASTO_COMUN_PAGO_CERO para el período '||p_anno_mes_pcgc||
                 ', edif '||p_id_edif||', depto '||p_nro_depto||'.';
    WHEN OTHERS THEN
        p_msg := 'ERROR en sp_ins_gasto_comun_pago_cero: '||SQLERRM;
        RAISE;
END;
/
SHOW ERRORS;

/* 3. PROCEDIMIENTO PRINCIPAL:
      - Genera morosos sin pago en últimos 2 meses
      - Inserta en GASTO_COMUN_PAGO_CERO 
      - Actualiza GASTO_COMUN.multa_gc del período procesado
      - IN / OUT / IN OUT + excepciones */
CREATE OR REPLACE PROCEDURE sp_proc_morosos_gc (
    p_anno_mes_pcgc IN  NUMBER,         -- ej: 202605 (mayo 2026)
    p_valor_uf      IN  NUMBER,         -- ej: 29509
    p_total_reg     OUT NUMBER,         -- total de filas insertadas
    p_msg           IN OUT VARCHAR2     -- mensaje acumulado (IN OUT)
)
IS
    /* Excepciones personalizadas */
    e_periodo_invalido EXCEPTION;
    e_uf_invalida      EXCEPTION;

    /* Variables de período */
    v_fecha_base        DATE;           -- 1er día del período procesado
    v_fecha_prev1       DATE;           -- 1er día del mes anterior
    v_fecha_prev2       DATE;           -- 1er día de dos meses antes
    v_periodo_prev1     NUMBER;         -- YYYYMM del mes anterior
    v_periodo_prev2     NUMBER;         -- YYYYMM de dos meses antes

    /* Variables de cálculo por depto */
    v_cnt_impagos       NUMBER;
    v_multa             NUMBER;
    v_fecha_corte       DATE;
    v_obs               VARCHAR2(80);

    v_tmp_msg           VARCHAR2(4000);

    /* Cursor: lista “candidata” de deptos del período procesado (base) */
    CURSOR c_deptos IS
        SELECT
            gc.anno_mes_pcgc,
            gc.id_edif,
            e.nombre_edif,
            /* RUN administrador: numrun + '-' + dv */
            TO_CHAR(a.numrun_adm)||'-'||a.dvrun_adm AS run_adm,
            /* Nombre completo administrador */
            TRIM(a.pnombre_adm||' '||NVL(a.snombre_adm,'')||' '||a.appaterno_adm||' '||NVL(a.apmaterno_adm,'')) AS nombre_adm,
            gc.nro_depto,
            /* RUN responsable: numrun + '-' + dv */
            TO_CHAR(r.numrun_rpgc)||'-'||r.dvrun_rpgc AS run_resp,
            /* Nombre completo responsable */
            TRIM(r.pnombre_rpgc||' '||NVL(r.snombre_rpgc,'')||' '||r.appaterno_rpgc||' '||NVL(r.apmaterno_rpgc,'')) AS nombre_resp,
            gc.fecha_pago_gc
        FROM GASTO_COMUN gc
       INNER JOIN EDIFICIO e
          ON e.id_edif = gc.id_edif
       INNER JOIN ADMINISTRADOR a
          ON a.numrun_adm = e.numrun_adm
       INNER JOIN RESPONSABLE_PAGO_GASTO_COMUN r
          ON r.numrun_rpgc = gc.numrun_rpgc
        WHERE gc.anno_mes_pcgc = p_anno_mes_pcgc
        ORDER BY e.nombre_edif, gc.nro_depto;

BEGIN
    p_total_reg := 0;

    /* 3.1: Validaciones de entrada */
    IF p_anno_mes_pcgc IS NULL OR LENGTH(TO_CHAR(p_anno_mes_pcgc)) <> 6 THEN
        RAISE e_periodo_invalido;
    END IF;

    IF p_valor_uf IS NULL OR p_valor_uf <= 0 THEN
        RAISE e_uf_invalida;
    END IF;

    /* 3.2: Verificar que el período existe en PERIODO_COBRO_GASTO_COMUN */
    DECLARE
        v_dummy NUMBER;
    BEGIN
        SELECT 1
          INTO v_dummy
          FROM PERIODO_COBRO_GASTO_COMUN
         WHERE anno_mes_pcgc = p_anno_mes_pcgc;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE e_periodo_invalido;
    END;

    /* 3.3: Calcular períodos previos, últimos 2 meses respecto al período procesado */
    v_fecha_base    := TO_DATE(TO_CHAR(p_anno_mes_pcgc) || '01', 'YYYYMMDD');
    v_fecha_prev1   := ADD_MONTHS(v_fecha_base, -1);
    v_fecha_prev2   := ADD_MONTHS(v_fecha_base, -2);
    v_periodo_prev1 := TO_NUMBER(TO_CHAR(v_fecha_prev1, 'YYYYMM'));
    v_periodo_prev2 := TO_NUMBER(TO_CHAR(v_fecha_prev2, 'YYYYMM'));

    /* 3.4: Limpieza controlada, solo el período que se está procesando */
    DELETE FROM GASTO_COMUN_PAGO_CERO
     WHERE anno_mes_pcgc = p_anno_mes_pcgc;

    /* 3.5: Recorrer deptos del período actual y evaluar impagos en prev1 y prev2 */
    FOR reg IN c_deptos LOOP

        /* Contar “períodos impagos” en los últimos 2 meses
           Regla: impago del período X = NO existe ningún pago en PAGO_GASTO_COMUN para X */
        v_cnt_impagos := 0;

        /* Verificar impago en período prev1 */
        DECLARE
            v_cnt_pagos NUMBER;
        BEGIN
            SELECT COUNT(*)
              INTO v_cnt_pagos
              FROM PAGO_GASTO_COMUN pgc
             WHERE pgc.anno_mes_pcgc = v_periodo_prev1
               AND pgc.id_edif       = reg.id_edif
               AND pgc.nro_depto     = reg.nro_depto;

            IF v_cnt_pagos = 0 THEN
                v_cnt_impagos := v_cnt_impagos + 1;
            END IF;
        END;

        /* Verificar impago en período prev2 */
        DECLARE
            v_cnt_pagos NUMBER;
        BEGIN
            SELECT COUNT(*)
              INTO v_cnt_pagos
              FROM PAGO_GASTO_COMUN pgc
             WHERE pgc.anno_mes_pcgc = v_periodo_prev2
               AND pgc.id_edif       = reg.id_edif
               AND pgc.nro_depto     = reg.nro_depto;

            IF v_cnt_pagos = 0 THEN
                v_cnt_impagos := v_cnt_impagos + 1;
            END IF;
        END;

        /* Si NO tiene impagos en los últimos 2 meses, no se registra ni se multa */
        IF v_cnt_impagos = 0 THEN
            /* Condición explícita exigida por enunciado, con IFN */
            NULL;
        ELSE
            /* 3.6: Calcular multa y observación */
            v_multa := fn_calc_multa_pago_cero(v_cnt_impagos, p_valor_uf);

            /* Si la función devuelve NULL, es un error de cálculo */
            IF v_multa IS NULL THEN
                RAISE_APPLICATION_ERROR(-20010, 'No fue posible calcular multa (UF inválida o error interno).');
            END IF;

            /* Observación:
               - 1 período impago -> aviso
               -> 1 período impago -> fecha de corte = fecha_pago_gc del período procesado */
            IF v_cnt_impagos = 1 THEN
                v_obs := 'AVISO CORTE COMBUSTIBLE Y AGUA';
            ELSE
                v_fecha_corte := reg.fecha_pago_gc;
                v_obs := 'CORTE COMBUSTIBLE Y AGUA EL ' || TO_CHAR(v_fecha_corte, 'DD/MM/YYYY');
            END IF;

            /* 3.7: Insertar en tabla de salida, usa procedimiento insertador */
            sp_ins_gasto_comun_pago_cero(
                p_anno_mes_pcgc   => p_anno_mes_pcgc,
                p_id_edif         => reg.id_edif,
                p_nombre_edif     => reg.nombre_edif,
                p_run_adm         => reg.run_adm,
                p_nombre_adm      => reg.nombre_adm,
                p_nro_depto       => reg.nro_depto,
                p_run_resp        => reg.run_resp,
                p_nombre_resp     => reg.nombre_resp,
                p_valor_multa     => v_multa,
                p_observacion     => v_obs,
                p_msg             => v_tmp_msg
            );

            p_total_reg := p_total_reg + 1;

            /* 3.8: Actualizar multa_gc en GASTO_COMUN del período procesado */
            UPDATE GASTO_COMUN
               SET multa_gc = v_multa
             WHERE anno_mes_pcgc = p_anno_mes_pcgc
               AND id_edif       = reg.id_edif
               AND nro_depto     = reg.nro_depto;

            /* Acumular mensajes (IN OUT) */
            p_msg := NVL(p_msg,'') || CHR(10) || v_tmp_msg;
        END IF;

    END LOOP;

    /* 3.9: Mensaje final */
    p_msg := NVL(p_msg,'') || CHR(10) ||
             'FIN: Período '||p_anno_mes_pcgc||' | UF='||p_valor_uf||
             ' | Registros generados='||p_total_reg;

    COMMIT;

EXCEPTION
    WHEN e_periodo_invalido THEN
        ROLLBACK;
        p_msg := 'ERROR: período inválido o no existe en PERIODO_COBRO_GASTO_COMUN. Recibido='||NVL(TO_CHAR(p_anno_mes_pcgc),'NULL');
        RAISE;

    WHEN e_uf_invalida THEN
        ROLLBACK;
        p_msg := 'ERROR: UF inválida. Debe ser > 0. Recibido='||NVL(TO_CHAR(p_valor_uf),'NULL');
        RAISE;

    WHEN OTHERS THEN
        ROLLBACK;
        p_msg := 'ERROR inesperado en sp_proc_morosos_gc: '||SQLERRM;
        RAISE;
END;
/
SHOW ERRORS;

/* 4. BLOQUE DE PRUEBA:
      - Ejecutar para MAYO del AÑO ACTUAL
      - UF = 29.509
      (año dinámico: se construye YYYY05 con SYSDATE) */
DECLARE
    v_periodo_mayo NUMBER(6);
    v_uf           NUMBER := 29509;
    v_total        NUMBER;
    v_msg          VARCHAR2(4000);
BEGIN
    /* Mayo del año actual (dinámico, sin fecha fija) */
    v_periodo_mayo := TO_NUMBER(TO_CHAR(TRUNC(SYSDATE,'YYYY'), 'YYYY') || '05');

    /* Ejecutar proceso principal */
    sp_proc_morosos_gc(
        p_anno_mes_pcgc => v_periodo_mayo,
        p_valor_uf      => v_uf,
        p_total_reg     => v_total,
        p_msg           => v_msg
    );

    DBMS_OUTPUT.PUT_LINE('Total registros insertados: '||v_total);
    DBMS_OUTPUT.PUT_LINE('Mensajes: '||CHR(10)||v_msg);
END;
/
/* 5) CONSULTAS DE VERIFICACIÓN */

/* Tabla de deudores, orden solicitado: edificio asc, depto asc */
SELECT *
  FROM GASTO_COMUN_PAGO_CERO
 ORDER BY nombre_edif, nro_depto;

/* Multas aplicadas en GASTO_COMUN para el período procesado, mayo del año actual */
SELECT
    anno_mes_pcgc,
    id_edif,
    nro_depto,
    fecha_desde_gc,
    fecha_hasta_gc,
    fecha_pago_gc,
    multa_gc
FROM GASTO_COMUN
WHERE anno_mes_pcgc = TO_NUMBER(TO_CHAR(TRUNC(SYSDATE,'YYYY'), 'YYYY') || '05')
  AND NVL(multa_gc,0) > 0
ORDER BY id_edif, nro_depto;