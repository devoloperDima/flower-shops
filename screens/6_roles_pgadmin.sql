-- Группы ролей, их описание и участники
SELECT r.rolname AS "группа",
       shobj_description(r.oid, 'pg_authid') AS "назначение",
       r.rolcanlogin AS "вход",
       string_agg(m.rolname || CASE WHEN m.rolinherit THEN '' ELSE ' (NOINHERIT)' END,
                  ', ' ORDER BY m.rolname) AS "участники"
  FROM pg_roles r
  LEFT JOIN pg_auth_members am ON am.roleid = r.oid
  LEFT JOIN pg_roles m ON m.oid = am.member
 WHERE r.rolname LIKE 'grp\_%'
 GROUP BY r.oid, r.rolname, r.rolcanlogin
 ORDER BY 1;
