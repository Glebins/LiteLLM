#!/usr/bin/env bash
# Развёртывание AI Gateway на внутреннем хосте: xray-клиент (туннель) + LiteLLM + PostgreSQL.
#
# Запуск от root из папки, куда скопированы deploy.sh, litellm/ и xray/:
#   sudo ./deploy.sh
# Версии образов — в litellm/docker-compose.yml и xray/docker-compose.yml.
#
# Повторный запуск безопасен: конфиги и образы обновляются, .env и база сохраняются.
# Результат — в /opt/aigw (переопределить: TARGET=/путь).
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: '&' в замене ${x//a/b} — буквально

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${TARGET:-/opt/aigw}"
NET=aigw
FAILED=0

log()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '  OK    %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; }
die()  { printf '\nОШИБКА: %s\n' "$*" >&2; exit 1; }

# Значение KEY из env-файла (файл не исполняется, кавычки по краям снимаются)
env_get() {
  local v
  v="$(sed -n "s/^$2=//p" "$1" | tail -n1)"
  case "$v" in \"*\"|\'*\') v="${v:1:${#v}-2}" ;; esac
  printf '%s' "$v"
}
# Записать KEY=VALUE в env-файл; значение идёт через окружение awk, а не через sed
env_set() {
  local tmp
  tmp="$(mktemp "$1.XXXXXX")"
  K="$2" V="$3" awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"]; done = 0 }
    index($0, k "=") == 1 { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }' "$1" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$1"
}
rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
db_exists() { [ -n "$(ls -A "$TARGET/litellm/data/postgres" 2>/dev/null)" ]; }
# Контейнер с таким именем уже есть, но поднят не из нашего каталога — не трогаем, останавливаемся
check_owner() {
  local wd
  wd="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$1" 2>/dev/null)" || return 0
  [ "$wd" = "$2" ] || die "контейнер $1 уже существует и поднят не из $2 (а из: $wd). Остановите его: docker rm -f $1"
}

# ---------------------------------------------------------------------------------------
log "1. Проверка окружения"
[ "$(id -u)" -eq 0 ] || die "запускать от root (sudo)"
command -v docker >/dev/null || die "не установлен docker"
docker info >/dev/null 2>&1 || die "docker daemon недоступен"
docker compose version >/dev/null 2>&1 || die "нет docker compose v2 (пакет docker-compose-plugin)"
for f in litellm/docker-compose.yml litellm/config.yaml litellm/.env.example \
         xray/docker-compose.yml xray/config.json; do
  [ -f "$SRC/$f" ] || die "нет $SRC/$f — копируйте deploy.sh вместе с папками litellm/ и xray/"
done
LITELLM_IMAGE="$(sed -n 's/^[[:space:]]*image:[[:space:]]*\(ghcr\.io\/berriai\/litellm:[^[:space:]]*\).*/\1/p' "$SRC/litellm/docker-compose.yml" | head -n1)"
[ -n "$LITELLM_IMAGE" ] || die "в litellm/docker-compose.yml не найден образ ghcr.io/berriai/litellm:<тег>"
LITELLM_TAG="${LITELLM_IMAGE#*:}"; LITELLM_TAG="${LITELLM_TAG%%@*}"
[[ "$LITELLM_TAG" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-stable(\.[0-9]+)?)?$ ]] \
  || die "образ LiteLLM $LITELLM_IMAGE — нужен стабильный релиз (не latest, main-*, -rc, -dev, nightly)"
[[ "$LITELLM_TAG" =~ (^|[^0-9])1\.82\.[78]([^0-9]|$) ]] && die "версии LiteLLM 1.82.7 и 1.82.8 скомпрометированы"
ok "docker $(docker version -f '{{.Server.Version}}'), compose $(docker compose version --short)"
ok "LiteLLM $LITELLM_TAG"
# Без автозапуска docker после перезагрузки не поднимется ни один контейнер
if command -v systemctl >/dev/null && ! systemctl is-enabled -q docker 2>/dev/null; then
  systemctl enable -q docker && ok "docker включён в автозапуск" || warn "не удалось включить автозапуск docker"
fi
check_owner xray "$TARGET/xray"
check_owner litellm "$TARGET/litellm"
check_owner litellm-db "$TARGET/litellm"

# ---------------------------------------------------------------------------------------
log "2. Файлы и секреты в $TARGET"
install -d -m 700 "$TARGET" "$TARGET/litellm" "$TARGET/xray"
install -m 644 "$SRC/litellm/docker-compose.yml" "$TARGET/litellm/docker-compose.yml"
install -m 644 "$SRC/litellm/config.yaml"        "$TARGET/litellm/config.yaml"
install -m 644 "$SRC/litellm/.env.example"       "$TARGET/litellm/.env.example"
install -m 644 "$SRC/xray/docker-compose.yml"    "$TARGET/xray/docker-compose.yml"
ok "конфиги скопированы"

# .env LiteLLM: создаётся на месте, с хоста не выносится
ENVF="$TARGET/litellm/.env"
if [ ! -f "$ENVF" ]; then
  db_exists && die "есть база $TARGET/litellm/data/postgres, но нет .env: без прежних LITELLM_SALT_KEY и POSTGRES_PASSWORD она нечитаема. Верните .env"
  install -m 600 "$TARGET/litellm/.env.example" "$ENVF"
  ok "создан $ENVF из шаблона"
fi
chown root:root "$ENVF"; chmod 600 "$ENVF"

if [ -z "$(env_get "$ENVF" POSTGRES_PASSWORD)" ]; then
  db_exists && die "POSTGRES_PASSWORD пуст, а база уже создана — впишите прежний пароль в $ENVF"
  env_set "$ENVF" POSTGRES_PASSWORD "$(rand_hex 24)"; ok "сгенерирован POSTGRES_PASSWORD"
fi
if [ -z "$(env_get "$ENVF" LITELLM_SALT_KEY)" ]; then
  db_exists && die "LITELLM_SALT_KEY пуст, а база уже создана — без прежнего salt её секреты нечитаемы"
  env_set "$ENVF" LITELLM_SALT_KEY "$(rand_hex 32)"; ok "сгенерирован LITELLM_SALT_KEY (больше не менять)"
fi
if [ -z "$(env_get "$ENVF" LITELLM_MASTER_KEY)" ]; then
  env_set "$ENVF" LITELLM_MASTER_KEY "sk-$(rand_hex 32)"; ok "сгенерирован LITELLM_MASTER_KEY"
fi
[[ "$(env_get "$ENVF" LITELLM_MASTER_KEY)" == sk-* ]] || die "LITELLM_MASTER_KEY должен начинаться с sk-"

for k in ANTHROPIC_API_KEY GEMINI_API_KEY DASHSCOPE_API_KEY OPENROUTER_API_KEY; do
  if [ -z "$(env_get "$ENVF" "$k")" ]; then
    [ -t 0 ] || die "$k пуст, а спросить его негде (нет терминала) — впишите в $ENVF"
    read -rsp "  Введите $k (ввод скрыт): " val; echo
    [ -n "$val" ] || die "$k не введён"
    env_set "$ENVF" "$k" "$val"; unset val
    ok "$k записан в .env"
  fi
done
[ "$(env_get "$ENVF" HTTPS_PROXY)" = "http://xray:3128" ] \
  || warn "HTTPS_PROXY в .env не http://xray:3128 — LiteLLM не выйдет наружу"

# Параметры туннеля -> config.json xray
TUN="$TARGET/xray/tunnel.env"
if [ -f "$SRC/xray/tunnel.env" ]; then install -m 600 "$SRC/xray/tunnel.env" "$TUN"; fi
[ -f "$TUN" ] || die "нет параметров туннеля: заполните xray/tunnel.env по образцу xray/tunnel.env.example"
chown root:root "$TUN"; chmod 600 "$TUN"
XS="$(env_get "$TUN" XRAY_SERVER)"; XU="$(env_get "$TUN" XRAY_UUID)"; XP="$(env_get "$TUN" XRAY_PATH)"
[[ "$XS" =~ ^[A-Za-z0-9.-]+$ ]] || die "XRAY_SERVER в tunnel.env: нужен домен VPS"
[[ "$XU" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || die "XRAY_UUID в tunnel.env: нужен UUID"
[[ "$XP" =~ ^/[A-Za-z0-9._~/-]*/$ ]] || die "XRAY_PATH в tunnel.env: путь со слешами по краям, например /abc123/"
cfg="$(cat "$SRC/xray/config.json")"
cfg="${cfg//<SERVER>/$XS}"; cfg="${cfg//<ID>/$XU}"; cfg="${cfg//<PATH>/$XP}"
[[ "$cfg" != *"<"*">"* ]] || die "в xray/config.json остались незаполненные <...>"
tmp="$(mktemp "$TARGET/xray/config.json.XXXXXX")"
printf '%s\n' "$cfg" > "$tmp"; chmod 644 "$tmp"; mv "$tmp" "$TARGET/xray/config.json"
unset cfg
ok "config.json xray собран (сервер $XS)"

# Доверенные сертификаты хоста для xray (включая корневой FortiGate)
CA=""
for c in ${CA_BUNDLE:-} /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem; do
  if [ -f "$c" ]; then CA="$c"; break; fi
done
[ -n "$CA" ] || die "не найден системный набор сертификатов хоста"
install -m 644 "$(readlink -f "$CA")" "$TARGET/xray/ca-certificates.crt"
ok "сертификаты хоста: $CA"

# ---------------------------------------------------------------------------------------
log "3. Docker-сеть $NET"
if docker network inspect "$NET" >/dev/null 2>&1; then
  [ "$(docker network inspect -f '{{.Internal}}' "$NET")" = "true" ] \
    || die "сеть $NET есть, но не internal — у LiteLLM будет прямой выход. Пересоздайте: docker network rm $NET"
  ok "сеть $NET есть (internal)"
else
  docker network create --driver bridge --internal "$NET" >/dev/null
  ok "создана сеть $NET (internal: выхода наружу нет)"
fi

# ---------------------------------------------------------------------------------------
log "4. Образы"
docker compose -f "$TARGET/xray/docker-compose.yml" pull -q || die "не удалось скачать образ xray"
docker compose -f "$TARGET/litellm/docker-compose.yml" pull -q || die "не удалось скачать образы LiteLLM"
ok "образы скачаны (версии — в docker-compose.yml)"

# ---------------------------------------------------------------------------------------
log "5. Xray-клиент"
docker compose -f "$TARGET/xray/docker-compose.yml" up -d --force-recreate >/dev/null
sleep 3
[ "$(docker inspect -f '{{.State.Running}}' xray)" = "true" ] || die "xray не запустился: docker logs xray"
ok "xray запущен"
if command -v curl >/dev/null; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --socks5-hostname 127.0.0.1:8443 https://api.anthropic.com/ || true)"
  if [ "$code" != "000" ]; then ok "туннель: api.anthropic.com ответил HTTP $code"
  else die "туннель не работает: docker logs xray --tail 50"; fi
else
  warn "curl нет — проверка туннеля с хоста пропущена (будет в шаге 7)"
fi

# ---------------------------------------------------------------------------------------
log "6. LiteLLM"
docker compose -f "$TARGET/litellm/docker-compose.yml" up -d db >/dev/null
docker compose -f "$TARGET/litellm/docker-compose.yml" up -d --force-recreate litellm litellm-port >/dev/null
printf '  ждём healthy (до 5 мин)'
st=none
for _ in $(seq 1 60); do
  st="$(docker inspect -f '{{.State.Health.Status}}' litellm 2>/dev/null || echo none)"
  [ "$st" = healthy ] && break
  printf '.'; sleep 5
done
echo
[ "$st" = healthy ] || die "LiteLLM не поднялся (статус: $st): docker logs litellm --tail 100"
ok "LiteLLM healthy"
db="$(docker exec litellm python -c "import json,urllib.request as u; print(json.load(u.urlopen('http://127.0.0.1:4000/health/readiness', timeout=10)).get('db'))" 2>/dev/null || true)"
[ "$db" = connected ] && ok "база: connected" || { warn "база: ${db:-нет ответа}"; FAILED=1; }

# ---------------------------------------------------------------------------------------
log "7. Изоляция выхода LiteLLM"
docker exec -i litellm python - <<'PY' || FAILED=1
import urllib.request as u, urllib.error as e, sys
ALLOW = ["https://api.anthropic.com", "https://api.openai.com", "https://openrouter.ai/api/v1/models",
         "https://generativelanguage.googleapis.com", "https://dashscope-intl.aliyuncs.com",
         "https://api.deepseek.com"]
BLOCK = ["https://example.com", "https://storage.googleapis.com", "https://oss-ap-southeast-1.aliyuncs.com"]

def probe(url, direct=False):
    op = u.build_opener(u.ProxyHandler({})) if direct else u.build_opener()
    try:
        return True, "HTTP %s" % op.open(url, timeout=15).status
    except e.HTTPError as x:
        return True, "HTTP %s" % x.code      # любой HTTP-ответ — соединение прошло
    except Exception as x:
        return False, ("%s: %s" % (type(x).__name__, getattr(x, "reason", x)))[:90]

bad = 0
for kind, url, direct in ([("пропуск", a, False) for a in ALLOW] + [("блок   ", b, False) for b in BLOCK]
                          + [("напрямую", "https://api.anthropic.com", True)]):
    passed, info = probe(url, direct)
    if kind != "пропуск":
        passed = not passed
    bad += not passed
    print("  %-5s %-8s %-45s %s" % ("OK" if passed else "FAIL", kind, url, info))
sys.exit(1 if bad else 0)
PY

# ---------------------------------------------------------------------------------------
log "8. Итог"
echo "  Каталог:   $TARGET (litellm/, xray/; секреты: litellm/.env, xray/tunnel.env — только на этом хосте)"
echo "  Образы и их digest (в паспорт системы):"
for i in $(docker compose -f "$TARGET/xray/docker-compose.yml" config --images) \
         $(docker compose -f "$TARGET/litellm/docker-compose.yml" config --images); do
  echo "    $i  $(docker image inspect "$i" -f '{{index .RepoDigests 0}}' 2>/dev/null | sed 's/.*@//')"
done
echo "  LiteLLM:   http://127.0.0.1:4000 на хосте (снаружи — ssh -L 4000:127.0.0.1:4000)"
echo "  Мастер-ключ: grep ^LITELLM_MASTER_KEY $ENVF  (на хосте, никуда не копировать)"
if [ -f "$SRC/xray/tunnel.env" ] && [ "$SRC" != "$TARGET" ]; then
  echo "  Удалите исходник с параметрами туннеля: rm $SRC/xray/tunnel.env"
fi
if [ "$FAILED" -ne 0 ]; then
  die "часть проверок не пройдена — см. FAIL/WARN выше и DEPLOY.md"
fi
echo
echo "Готово. Дальше — проверки из DEPLOY.md."
