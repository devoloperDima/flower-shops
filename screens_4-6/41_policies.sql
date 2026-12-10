SELECT c.relname AS "таблица",
       c.relrowsecurity AS "RLS",
       count(p.policyname) AS "политик",
       string_agg(DISTINCT p.cmd, ', ') AS "команды",
       (SELECT string_agg(DISTINCT r, ', ' ORDER BY r)
          FROM pg_policies p2, unnest(p2.roles) r
         WHERE p2.tablename = c.relname) AS "группы"
  FROM pg_class c
  LEFT JOIN pg_policies p ON p.tablename = c.relname AND p.schemaname = 'public'
 WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND c.relrowsecurity
 GROUP BY c.relname, c.relrowsecurity
 ORDER BY 1;
