#!/bin/sh
# Развёртывание БД по этапам.
#   ./run_all.sh [ЭТАП] [параметры psql]
#   ЭТАП — номер последнего применяемого этапа (1–6), по умолчанию 6.
#   Пример для промежуточной сдачи (этапы 1–3):  ./run_all.sh 3 -h localhost -p 5432
set -e
cd "$(dirname "$0")"
LAST=6
case "$1" in [1-6]) LAST=$1; shift;; esac
for stage in 1 2 3 4 5 6; do
    [ "$stage" -gt "$LAST" ] && break
    case $stage in
        1) files="01_schema.sql";;
        2) files="02_data.sql";;
        3) files="03_roles.sql";;
        4) files="04_security.sql";;
        5) files="05_automation.sql 05_views_reports.sql";;
        6) files="06_indexes.sql";;
    esac
    for f in $files; do echo "== этап $stage: $f"; psql -X -q -v ON_ERROR_STOP=1 -U postgres "$@" -f "$f"; done
done
