-- Матрица привилегий групп на таблицы:
-- R — SELECT, I — INSERT, U — UPDATE, D — DELETE; * — право только на часть столбцов
SELECT c.relname AS "таблица",
       g.admin AS "админ", g.analyst AS "аналитик", g.manager AS "менеджер",
       g.florist AS "флорист", g.seller AS "продавец"
  FROM pg_class c
  CROSS JOIN LATERAL (
      SELECT max(r) FILTER (WHERE grp = 'grp_admin')   AS admin,
             max(r) FILTER (WHERE grp = 'grp_analyst') AS analyst,
             max(r) FILTER (WHERE grp = 'grp_manager') AS manager,
             max(r) FILTER (WHERE grp = 'grp_florist') AS florist,
             max(r) FILTER (WHERE grp = 'grp_seller')  AS seller
        FROM (SELECT grp,
                     coalesce(nullif(concat(
                        CASE WHEN has_table_privilege(grp, c.oid, 'SELECT') THEN 'R'
                             WHEN has_any_column_privilege(grp, c.oid, 'SELECT') THEN 'R*' END,
                        CASE WHEN has_table_privilege(grp, c.oid, 'INSERT') THEN 'I' END,
                        CASE WHEN has_table_privilege(grp, c.oid, 'UPDATE') THEN 'U'
                             WHEN has_any_column_privilege(grp, c.oid, 'UPDATE') THEN 'U*' END,
                        CASE WHEN has_table_privilege(grp, c.oid, 'DELETE') THEN 'D' END), ''), '—') AS r
                FROM unnest(ARRAY['grp_admin', 'grp_analyst', 'grp_manager',
                                  'grp_florist', 'grp_seller']) AS grp) x
  ) g
 WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r'
 ORDER BY 1;
