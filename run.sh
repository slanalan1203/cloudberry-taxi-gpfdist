#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

team=${1:-}
mailbox=${2:-}
if [[ $# -lt 1 || $# -gt 2 || ! $team =~ ^team[0-9]{2}$ ]] ||
   [[ $# -eq 2 && ! $mailbox =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,49}$ ]]; then
  fail 'Укажите teamNN и, для индивидуальной сдачи, имя почтового ящика без домена.'
fi
prefix=$team${mailbox:+_$mailbox}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
gpfdist_host=${GPFDIST_HOST:-team-05-nn}

load_environment() {
  local env_file=/usr/cloudberry-db/cloudberry-env.sh
  if [[ -r $env_file ]]; then
    set +u
    # Скрипт Cloudberry может читать ещё не заданные переменные.
    source "$env_file"
    set -u
  fi
}

if ! command -v psql >/dev/null; then
  load_environment
fi
command -v psql >/dev/null || fail 'psql не найден.'
command -v python3 >/dev/null || fail 'Для чтения заголовка CSV нужен python3.'

connection=(-X -w -U "$team" -d idp -v ON_ERROR_STOP=1)
if ! identity=$(psql "${connection[@]}" -Atqc 'SELECT current_user, current_database()' 2>/dev/null); then
  [[ -z ${PGHOST:-} ]] || fail "Проверьте подключение psql к заданному PGHOST=$PGHOST."
  load_environment
  connection+=(-h team-05-nn)
  identity=$(psql "${connection[@]}" -Atqc 'SELECT current_user, current_database()')
fi
[[ $identity == "$team|idp" ]] || fail "Неожиданные пользователь и БД: $identity."

# У каждого запуска своя копия. Убираем её и при сбое загрузки.
root=/srv/gpfdist
staged_csv=$(mktemp --suffix=.csv "$root/$team/taxi_small.XXXXXXXX")
cleanup() { rm -f -- "$staged_csv"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$root/taxi_small.csv" "$staged_csv"
chmod 644 "$staged_csv"

# gpfdist читает поля по порядку. Сохраняем порядок и все столбцы CSV.
metadata=$(python3 - "$staged_csv" <<'PY'
import csv
import os
import re
import sys

path = sys.argv[1]
known = {
    'tpeppickupdatetime': ('pickup_at', 'timestamp'),
    'pickupdatetime': ('pickup_at', 'timestamp'),
    'pickupat': ('pickup_at', 'timestamp'),
    'tpepdropoffdatetime': ('dropoff_at', 'timestamp'),
    'dropoffdatetime': ('dropoff_at', 'timestamp'),
    'dropoffat': ('dropoff_at', 'timestamp'),
    'pulocationid': ('pickup_location_id', 'integer'),
    'pickuplocationid': ('pickup_location_id', 'integer'),
    'dolocationid': ('dropoff_location_id', 'integer'),
    'dropofflocationid': ('dropoff_location_id', 'integer'),
    'tripdistance': ('trip_distance', 'numeric'),
    'totalamount': ('total_amount', 'numeric'),
}
required = {'pickup_at', 'pickup_location_id', 'trip_distance', 'total_amount'}

with open(path, newline='', encoding='utf-8-sig') as source:
    reader = csv.reader(source, strict=True)
    header = next(reader, [])
    names = set()
    definitions = []
    for index, field in enumerate(header, 1):
        normalized = re.sub(r'[^a-z0-9]+', '_', field.lower()).strip('_')
        name, sql_type = known.get(normalized.replace('_', ''),
                                   (normalized or f'column_{index}', 'text'))
        if name in names or len(name) > 63:
            sys.exit(f'Повторяющееся или слишком длинное имя столбца CSV: {field!r}')
        names.add(name)
        definitions.append(f'"{name}" {sql_type}')
    if not required <= names:
        sys.exit('В CSV отсутствуют поля: ' + ', '.join(sorted(required - names)))

    count = 0
    for count, row in enumerate(reader, 1):
        if len(row) != len(header):
            sys.exit(f'Неверное число полей в записи CSV №{count}')
    if count == 0:
        sys.exit('CSV не содержит поездок.')

print(count)
print(os.path.getsize(path))
print(', '.join(definitions))
PY
)
{
  read -r source_rows
  read -r source_bytes
  IFS= read -r csv_columns
} <<< "$metadata"

psql "${connection[@]}" \
  -v team="$team" \
  -v ext_table="${prefix}_ext" \
  -v taxi_table="${prefix}_taxi" \
  -v daily_table="${prefix}_daily" \
  -v gpfdist_url="gpfdist://$gpfdist_host:8081/$team/${staged_csv##*/}" \
  -v source_rows="$source_rows" -v source_bytes="$source_bytes" \
  -v csv_columns="$csv_columns" -f "$script_dir/load.sql"

cleanup
[[ ! -e $staged_csv ]] || fail "Временный CSV остался в $staged_csv."
trap - EXIT
printf 'Временный CSV удалён: %s\n' "$staged_csv"
