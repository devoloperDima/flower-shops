#!/bin/zsh
# Выполняет сценарии скриншотов на PostgreSQL 18 (порт 5434) и сохраняет вывод в out/
cd "$(dirname "$0")"
mkdir -p out
printf 'Пароль пользователя postgres (PostgreSQL 18): '
read -rs PGPASSWORD; echo
export PGPASSWORD PSQLRC=psqlrc LC_ALL=en_US.UTF-8
for f in [1-9]_*.sql; do
    # script(1) запускает psql в псевдотерминале: результаты и ошибки идут в правильном порядке
    script -q "out/${f%.sql}.txt" /Library/PostgreSQL/18/bin/psql -U postgres -p 5434 -d flower_shop -f "$f" > /dev/null
    echo "готово: $f"
done
unset PGPASSWORD
echo "Все сценарии выполнены."
