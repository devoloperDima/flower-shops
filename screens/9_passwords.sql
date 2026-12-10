SELECT login AS "логин", left(password_hash, 29) || '…' AS "bcrypt-хеш", is_active AS "активна"
  FROM app_user ORDER BY user_id;
SELECT rolname AS "роль", left(rolpassword, 30) || '…' AS "хранимый пароль"
  FROM pg_authid WHERE rolcanlogin AND rolname <> 'postgres' ORDER BY 1;
SHOW password_encryption;
