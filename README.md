# ⚡ SQL Server — Optimización de Consultas para DWH

Colección de patrones de optimización SQL aplicados en entornos de Data Warehouse sobre SQL Server 2019. Cada ejemplo incluye la versión original lenta, la versión optimizada y la explicación de la mejora.

## 🎯 Contexto

Consultas reales (anonimizadas) utilizadas para reportes ejecutivos diarios sobre tablas de millones de registros en el DWH de una institución financiera.

## 📁 Contenido

```
sql-optimization-dwh/
├── README.md
├── 01_window_functions.sql      # ROW_NUMBER, RANK, LAG/LEAD
├── 02_ctes_vs_subqueries.sql    # CTEs para legibilidad y performance
├── 03_indexes_strategy.sql      # Índices columnares y filtrados
├── 04_incremental_load.sql      # Patrones de carga incremental
├── 05_aml_queries.sql           # Consultas de cumplimiento
└── 06_performance_tips.sql      # Tips y anti-patrones comunes
```

## ✅ Principios Aplicados

- Evitar `SELECT *` en producción
- Preferir JOINs sobre subconsultas correlacionadas
- Usar índices filtrados para consultas AML frecuentes
- CTEs para legibilidad sin sacrificio de performance
- `NOLOCK` solo donde la consistencia no es crítica (reportes históricos)

---
*Randy J. Tejeda Y. — BI Analyst | Santo Domingo, RD*
