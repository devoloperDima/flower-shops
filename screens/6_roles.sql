SELECT r.rolname AS "группа", r.rolcanlogin AS "вход",
       string_agg(m.rolname, ', ' ORDER BY m.rolname) AS "участники"
  FROM pg_roles r
  LEFT JOIN pg_auth_members am ON am.roleid = r.oid
  LEFT JOIN pg_roles m ON m.oid = am.member
 WHERE r.rolname LIKE 'grp\_%'
 GROUP BY r.rolname, r.rolcanlogin ORDER BY 1;
\du
