-- ============================================================
-- SQL Server — Optimización de Consultas para DWH Financiero
-- Autor  : Randy J. Tejeda Y. — BI Analyst
-- Motor  : SQL Server 2019+
-- ============================================================
-- Cada sección muestra: versión lenta → versión optimizada + explicación
-- ============================================================


-- ════════════════════════════════════════════════════════════
-- 1. WINDOW FUNCTIONS: Análisis sin múltiples pasadas
-- ════════════════════════════════════════════════════════════

-- ── Caso: Top 3 transacciones por cliente en el mes ──────────

-- ❌ LENTO: Subconsulta correlacionada (N pasadas por cada fila)
SELECT t.*
FROM dw.fact_transacciones t
WHERE t.monto_abs IN (
    SELECT TOP 3 monto_abs
    FROM dw.fact_transacciones t2
    WHERE t2.id_cliente_sk = t.id_cliente_sk
      AND t2.id_tiempo BETWEEN 20240101 AND 20240131
    ORDER BY monto_abs DESC
);

-- ✅ RÁPIDO: Window function (una sola pasada)
WITH ranked AS (
    SELECT
        t.id_cliente_sk,
        t.id_transaccion,
        t.monto_abs,
        t.id_tiempo,
        ROW_NUMBER() OVER (
            PARTITION BY t.id_cliente_sk
            ORDER BY t.monto_abs DESC
        ) AS rn
    FROM dw.fact_transacciones t WITH (NOLOCK)
    WHERE t.id_tiempo BETWEEN 20240101 AND 20240131
)
SELECT * FROM ranked WHERE rn <= 3;
-- Mejora: hasta 10x más rápido en tablas de >1M filas


-- ── Caso: Variación mes a mes por sucursal (LAG) ─────────────
SELECT
    c.sucursal,
    t.mes_num,
    t.anio,
    SUM(f.monto_abs)                                         AS monto_mes,
    LAG(SUM(f.monto_abs)) OVER (
        PARTITION BY c.sucursal
        ORDER BY t.anio, t.mes_num
    )                                                        AS monto_mes_anterior,
    SUM(f.monto_abs) - LAG(SUM(f.monto_abs)) OVER (
        PARTITION BY c.sucursal
        ORDER BY t.anio, t.mes_num
    )                                                        AS variacion,
    ROUND(
        100.0 * (SUM(f.monto_abs) - LAG(SUM(f.monto_abs)) OVER (
            PARTITION BY c.sucursal ORDER BY t.anio, t.mes_num
        )) / NULLIF(LAG(SUM(f.monto_abs)) OVER (
            PARTITION BY c.sucursal ORDER BY t.anio, t.mes_num
        ), 0),
    2)                                                       AS crecimiento_pct
FROM dw.fact_transacciones f WITH (NOLOCK)
INNER JOIN dw.dim_tiempo   t ON t.id_tiempo    = f.id_tiempo
INNER JOIN dw.dim_cliente  c ON c.id_cliente_sk = f.id_cliente_sk
WHERE t.anio >= 2023
  AND c.es_vigente = 1
GROUP BY c.sucursal, t.mes_num, t.anio
ORDER BY c.sucursal, t.anio, t.mes_num;


-- ════════════════════════════════════════════════════════════
-- 2. CTEs ENCADENADAS: Reporte ejecutivo legible y eficiente
-- ════════════════════════════════════════════════════════════

-- ── Caso: Resumen mensual ejecutivo con segmentación ─────────
WITH
-- Paso 1: Filtrar el período de interés
periodo AS (
    SELECT id_tiempo, fecha, mes_num, anio
    FROM dw.dim_tiempo
    WHERE anio = YEAR(GETDATE())
      AND mes_num = MONTH(GETDATE()) - 1   -- mes anterior completo
),

-- Paso 2: Hechos del período
txn_periodo AS (
    SELECT
        f.id_cliente_sk,
        f.monto_abs,
        f.es_debito,
        f.es_credito,
        f.es_sospechosa
    FROM dw.fact_transacciones f WITH (NOLOCK)
    INNER JOIN periodo p ON p.id_tiempo = f.id_tiempo
),

-- Paso 3: Agregar por segmento
resumen_segmento AS (
    SELECT
        c.segmento,
        COUNT(*)                        AS total_transacciones,
        COUNT(DISTINCT t.id_cliente_sk) AS clientes_activos,
        SUM(t.monto_abs)                AS monto_total,
        AVG(t.monto_abs)                AS monto_promedio,
        SUM(t.es_sospechosa)            AS alertas_aml
    FROM txn_periodo t
    INNER JOIN dw.dim_cliente c ON c.id_cliente_sk = t.id_cliente_sk
                                AND c.es_vigente = 1
    GROUP BY c.segmento
),

-- Paso 4: Total global para calcular participación
total AS (
    SELECT SUM(monto_total) AS gran_total FROM resumen_segmento
)

-- Resultado final
SELECT
    rs.segmento,
    rs.total_transacciones,
    rs.clientes_activos,
    FORMAT(rs.monto_total, 'N2')                AS monto_total,
    FORMAT(rs.monto_promedio, 'N2')             AS monto_promedio,
    rs.alertas_aml,
    FORMAT(100.0 * rs.monto_total / t.gran_total, 'N2') + '%' AS participacion
FROM resumen_segmento rs
CROSS JOIN total t
ORDER BY rs.monto_total DESC;


-- ════════════════════════════════════════════════════════════
-- 3. ÍNDICES ESTRATÉGICOS para DWH
-- ════════════════════════════════════════════════════════════

-- ── Índice columnar agrupado en la tabla de hechos ───────────
-- Para tablas de hechos con > 5M filas, el índice columnar
-- agrupado (CCI) mejora hasta 100x las consultas analíticas

CREATE CLUSTERED COLUMNSTORE INDEX CCI_fact_transacciones
    ON dw.fact_transacciones;
-- Nota: incompatible con índices no agrupados tradicionales en la misma tabla.
-- Crear NONCLUSTERED COLUMNSTORE si se necesitan ambos.


-- ── Índice filtrado para consultas AML frecuentes ────────────
-- Solo indexa el 2-5% de filas que interesan → menor tamaño, mayor velocidad
CREATE NONCLUSTERED INDEX IX_fact_sospechosas_tiempo
    ON dw.fact_transacciones (id_tiempo, id_cliente_sk)
    INCLUDE (monto_abs)
    WHERE es_sospechosa = 1;   -- Filtered Index


-- ── Índice con columnas incluidas para evitar key lookups ────
CREATE NONCLUSTERED INDEX IX_dim_cliente_segmento_activo
    ON dw.dim_cliente (segmento)
    INCLUDE (nombre_completo, sucursal, categoria_riesgo)
    WHERE es_vigente = 1;


-- ════════════════════════════════════════════════════════════
-- 4. CARGA INCREMENTAL EFICIENTE (Merge Pattern)
-- ════════════════════════════════════════════════════════════

-- ── Patrón MERGE para SCD Tipo 1 (upsert) ───────────────────
MERGE dw.dim_producto AS target
USING staging.productos AS source
    ON target.codigo_producto = source.codigo_producto
-- Actualizar si cambió algo
WHEN MATCHED AND (
    target.nombre_producto <> source.nombre_producto OR
    target.tasa_interes    <> source.tasa_interes    OR
    target.es_producto_activo <> source.es_activo
) THEN
    UPDATE SET
        target.nombre_producto    = source.nombre_producto,
        target.tasa_interes       = source.tasa_interes,
        target.es_producto_activo = source.es_activo,
        target.fecha_carga        = GETDATE()
-- Insertar si es nuevo
WHEN NOT MATCHED BY TARGET THEN
    INSERT (codigo_producto, nombre_producto, categoria, tipo_producto, tasa_interes, es_producto_activo)
    VALUES (source.codigo_producto, source.nombre_producto,
            source.categoria, source.tipo_producto,
            source.tasa_interes, source.es_activo)
-- Log de registros procesados
OUTPUT $action, inserted.codigo_producto, deleted.codigo_producto;


-- ════════════════════════════════════════════════════════════
-- 5. ANTI-PATRONES COMUNES (y sus soluciones)
-- ════════════════════════════════════════════════════════════

-- ❌ ANTI-PATRÓN: Función en columna de filtro (deshabilita índice)
SELECT * FROM dw.fact_transacciones
WHERE YEAR(fecha_procesamiento) = 2024;

-- ✅ SOLUCIÓN: Rango de fechas directo (usa índice)
SELECT * FROM dw.fact_transacciones
WHERE fecha_procesamiento >= '2024-01-01'
  AND fecha_procesamiento < '2025-01-01';

-- ─────────────────────────────────────────────────────────────

-- ❌ ANTI-PATRÓN: COUNT(*) en subconsulta para verificar existencia
SELECT * FROM dw.dim_cliente c
WHERE (SELECT COUNT(*) FROM dw.fact_transacciones f
       WHERE f.id_cliente_sk = c.id_cliente_sk) > 0;

-- ✅ SOLUCIÓN: EXISTS (se detiene en el primer match)
SELECT * FROM dw.dim_cliente c
WHERE EXISTS (
    SELECT 1 FROM dw.fact_transacciones f
    WHERE f.id_cliente_sk = c.id_cliente_sk
);

-- ─────────────────────────────────────────────────────────────

-- ❌ ANTI-PATRÓN: DISTINCT para eliminar duplicados del JOIN
SELECT DISTINCT c.cedula, c.nombre_completo
FROM dw.dim_cliente c
INNER JOIN dw.fact_transacciones f ON f.id_cliente_sk = c.id_cliente_sk;

-- ✅ SOLUCIÓN: GROUP BY o EXISTS según el caso
SELECT c.cedula, c.nombre_completo
FROM dw.dim_cliente c
WHERE c.es_vigente = 1
  AND EXISTS (
      SELECT 1 FROM dw.fact_transacciones f
      WHERE f.id_cliente_sk = c.id_cliente_sk
  );
