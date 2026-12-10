-- Стоп-критерий: пароли хранятся только в виде хешей
SELECT 'app_user (пользователи ИС)' AS "где хранится",
       login AS "учётная запись",
       left(password_hash, 29) || '…' AS "хранимое значение",
       'bcrypt (pgcrypto)' AS "алгоритм"
  FROM app_user
UNION ALL
SELECT 'pg_authid (роли PostgreSQL)', rolname,
       left(rolpassword, 29) || '…',
       split_part(rolpassword, '$', 1)
  FROM pg_authid
 WHERE rolcanlogin AND rolpassword IS NOT NULL AND rolname <> 'postgres'
UNION ALL
SELECT 'настройка сервера', 'password_encryption', current_setting('password_encryption'), '—'
ORDER BY 1, 2;
