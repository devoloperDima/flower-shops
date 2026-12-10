-- Привилегии на отдельные столбцы (выданы не на всю таблицу)
SELECT cp.table_name AS "таблица",
       cp.grantee AS "группа",
       cp.privilege_type AS "право",
       string_agg(cp.column_name, ', ' ORDER BY a.attnum) AS "разрешённые столбцы",
       (SELECT string_agg(a2.attname, ', ' ORDER BY a2.attnum)
          FROM pg_attribute a2
         WHERE a2.attrelid = ('public.' || cp.table_name)::regclass AND a2.attnum > 0
           AND NOT a2.attisdropped
           AND NOT has_column_privilege(cp.grantee, ('public.' || cp.table_name)::regclass,
                                        a2.attname, cp.privilege_type)) AS "запрещённые столбцы"
  FROM information_schema.column_privileges cp
  JOIN pg_attribute a ON a.attrelid = ('public.' || cp.table_name)::regclass
                     AND a.attname = cp.column_name
 WHERE cp.table_schema = 'public'
   AND cp.grantee LIKE 'grp\_%'
   AND NOT has_table_privilege(cp.grantee, ('public.' || cp.table_name)::regclass, cp.privilege_type)
 GROUP BY cp.table_name, cp.grantee, cp.privilege_type
 ORDER BY 1, 3, 2;
