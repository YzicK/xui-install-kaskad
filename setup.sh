#!/usr/bin/env bash
#
# setup.sh — автоустановка VPN-ноды (3x-ui + Xray-core) на чистую Ubuntu 22.04/24.04
#
# Использование:
#   sudo bash setup.sh
#
# Если рядом со скриптом лежит файл .env (см. .env.example, либо сгенерированный
# через config.html) — скрипт читает ответы из него и не переспрашивает то, что
# там уже заполнено. Если .env нет — все вопросы задаются интерактивно.
#
# Скрипт идемпотентен: повторный запуск переиспользует уже созданные домены,
# порты, сертификаты и inbound'ы вместо того, чтобы плодить дубликаты.

set -Eeuo pipefail

# =============================================================================
# Пути и глобальные настройки
# =============================================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

STATE_DIR="/etc/xui-setup"
STATE_FILE="$STATE_DIR/state.env"
CERTS_DIR="$STATE_DIR/certs"
# Шаблоны сайтов-заглушек встроены прямо в этот скрипт (см. extract_embedded_templates
# ниже) и распаковываются сюда при первом запуске — отдельная папка templates/ рядом
# со скриптом не нужна, setup.sh работает как один самостоятельный файл.
TEMPLATES_DIR="$STATE_DIR/templates"
WWW_ROOT="/var/www"
NGINX_AVAILABLE="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"
ACME_HOME="/root/.acme.sh"
LOG_FILE="/var/log/xui-setup.log"
SECRETS_FILE="/root/xui-secrets.txt"
INSTALL_MARKER="$STATE_DIR/installed"

XUI_INSTALL_DIR="/usr/local/x-ui"
XUI_INSTALL_SCRIPT_URL="https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh"

WARNINGS=()

# =============================================================================
# Логирование и обработка ошибок
# =============================================================================

# Человекочитаемый вывод всегда идёт в stderr (а не stdout) — это намеренно:
# часть функций (create_reality_inbound и т.п.) вызывается через command
# substitution "$(...)" и использует stdout как канал возврата значения.
# Если log/info/warn печатали бы в stdout, их текст подмешивался бы
# в возвращаемое значение и портил бы ключи/порты.
log(){ printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE" >/dev/null; printf '\033[36m==>\033[0m %s\n' "$*" >&2; }
info(){ printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"; printf '%s\n' "$*" >&2; }
warn(){ printf '[%s] ПРЕДУПРЕЖДЕНИЕ: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE" >/dev/null; printf '\033[33m[ПРЕДУПРЕЖДЕНИЕ]\033[0m %s\n' "$*" >&2; WARNINGS+=("$*"); }
err(){ printf '[%s] ОШИБКА: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE" >/dev/null; printf '\033[31m[ОШИБКА]\033[0m %s\n' "$*" >&2; }
die(){ err "$*"; echo; echo "Подробности смотрите в лог-файле: $LOG_FILE"; exit 1; }

on_error(){
  local line="$1"
  err "Скрипт остановлен из-за ошибки на строке $line."
  echo "Подробный лог: $LOG_FILE"
}
trap 'on_error $LINENO' ERR

mask_secret(){
  local s="$1"
  if [ -z "$s" ]; then echo ""; return; fi
  local n=${#s}
  if [ "$n" -le 4 ]; then echo "****"; else echo "***${s: -4}"; fi
}

# =============================================================================
# Базовые проверки окружения
# =============================================================================

banner(){
  echo "============================================================"
  echo " Автоустановка VPN-ноды: 3x-ui + Xray-core"
  echo " (интерактивный установщик, лог: $LOG_FILE)"
  echo "============================================================"
  echo
}

# disable_bracketed_paste — некоторые терминалы/SSH-клиенты оборачивают
# вставленный текст в escape-последовательности (ESC[200~...ESC[201~),
# которые обычный `read` не понимает и принимает как часть введённого текста —
# из-за этого домены/ответы могли выглядеть "неправильными" при первой попытке.
# Отключаем этот режим на время работы скрипта (если терминал вообще его знает —
# команда безвредна и просто ничего не сделает).
disable_bracketed_paste(){
  printf '\033[?2004l' > /dev/tty 2>/dev/null || true
}

require_root(){
  if [ "$(id -u)" -ne 0 ]; then
    die "Скрипт нужно запускать от root (например: sudo bash setup.sh)."
  fi
}

SUPPORTED_UBUNTU_VERSIONS=(22.04 24.04 26.04)

check_os(){
  if [ ! -f /etc/os-release ]; then
    die "Не удалось определить операционную систему (нет /etc/os-release). Скрипт поддерживает только Ubuntu LTS: ${SUPPORTED_UBUNTU_VERSIONS[*]}."
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  local ok=0 v
  for v in "${SUPPORTED_UBUNTU_VERSIONS[@]}"; do
    [ "${VERSION_ID:-}" = "$v" ] && ok=1 && break
  done
  if [ "${ID:-}" != "ubuntu" ] || [ "$ok" != "1" ]; then
    die "Скрипт поддерживает только Ubuntu LTS: ${SUPPORTED_UBUNTU_VERSIONS[*]}. Обнаружено: ${PRETTY_NAME:-неизвестно}."
  fi
  log "Операционная система: ${PRETTY_NAME}"
}

init_dirs(){
  mkdir -p "$STATE_DIR" "$CERTS_DIR"
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
}

check_ports_free(){
  local p line
  for p in 80 443; do
    line=$(ss -ltnp 2>/dev/null | grep -E ":${p}[[:space:]]" || true)
    if [ -n "$line" ]; then
      if [ -f "$INSTALL_MARKER" ] && echo "$line" | grep -qi 'nginx'; then
        info "Порт $p уже занят nginx от предыдущей установки этого скрипта — это ожидаемо, продолжаю."
        continue
      fi
      err "Порт $p уже занят другим процессом:"
      echo "$line" | tee -a "$LOG_FILE"
      die "Освободите порт $p (остановите процесс, который его слушает) и запустите скрипт снова."
    fi
  done
}

# =============================================================================
# Чтение .env и интерактивные вопросы
# =============================================================================

ENV_FILE_LOADED=0

load_env_file(){
  if [ -f "$ENV_FILE" ]; then
    log "Найден файл .env, читаю ответы из него: $ENV_FILE"
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
    ENV_FILE_LOADED=1
  else
    info "Файл .env не найден рядом со скриптом — вопросы будут заданы в терминале."
  fi
  if [ -f "$STATE_FILE" ]; then
    info "Найдено состояние предыдущей установки: $STATE_FILE"
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  fi
}

# ask VAR "текст вопроса" "значение_по_умолчанию" "регэксп_валидации" "текст ошибки"
# flush_tty_input — "сливает" всё, что уже случайно накопилось в буфере ввода
# терминала (лишняя пустая строка, недобитый \r, обрывок вставленного текста)
# ПЕРЕД тем, как задать реальный вопрос. Без этого первое чтение иногда съедает
# такой мусор вместо ответа пользователя, и вопрос приходится отвечать дважды.
flush_tty_input(){
  local _junk
  while read -r -t 0.05 _junk </dev/tty 2>/dev/null; do :; done
  return 0
}

# strip_cr — убирает завершающий \r (частая причина, по которой ввод выглядит
# правильным на экране, но не проходит проверку регэкспом: '$' в regex
# не совпадает, если после видимого текста остался невидимый \r).
strip_cr(){ printf '%s' "${1%$'\r'}"; }

ask(){
  local __var="$1" __prompt="$2" __default="${3:-}" __regex="${4:-}" __errmsg="${5:-Некорректное значение.}"
  local __current="${!__var:-}"
  if [ -n "$__current" ]; then
    return 0
  fi
  while :; do
    flush_tty_input
    if [ -n "$__default" ]; then
      read -r -p "$__prompt [$__default]: " __val </dev/tty
      __val=$(strip_cr "$__val")
      __val="${__val:-$__default}"
    else
      read -r -p "$__prompt: " __val </dev/tty
      __val=$(strip_cr "$__val")
    fi
    if [ -n "$__regex" ] && ! [[ "$__val" =~ $__regex ]]; then
      echo "  $__errmsg"
      continue
    fi
    if [ -z "$__regex" ] && [ -z "$__val" ]; then
      echo "  Значение не может быть пустым."
      continue
    fi
    printf -v "$__var" '%s' "$__val"
    export "$__var"
    break
  done
}

ask_secret(){
  local __var="$1" __prompt="$2"
  local __current="${!__var:-}"
  if [ -n "$__current" ]; then return 0; fi
  local __val
  flush_tty_input
  read -r -s -p "$__prompt: " __val </dev/tty
  echo
  __val=$(strip_cr "$__val")
  printf -v "$__var" '%s' "$__val"
  export "$__var"
}

# ask_confirm "текст вопроса" default(y|n) -> код возврата 0=да, 1=нет.
# Намеренно принимает только латинские y/n (плюс yes/no), а не да/нет:
# сравнение кириллических букв в bash-паттернах [...] зависит от локали и
# в POSIX/C-локали может ложно совпасть по первому байту UTF-8 — то есть
# "нет" мог случайно засчитаться как "да". y/n однозначны в любой локали.
ask_confirm(){
  local __prompt="$1" __default="${2:-n}" __hint __val
  if [ "$__default" = "y" ]; then __hint="Y/n"; else __hint="y/N"; fi
  while :; do
    flush_tty_input
    read -r -p "$__prompt ($__hint): " __val </dev/tty
    __val=$(strip_cr "$__val")
    __val="${__val:-$__default}"
    case "$__val" in
      y|Y|yes|Yes|YES) return 0 ;;
      n|N|no|No|NO) return 1 ;;
      *) echo "  Ответьте y или n." ;;
    esac
  done
}

ask_yesno(){
  # ask_yesno VAR "текст вопроса" default(yes|no)
  local __var="$1" __prompt="$2" __default="${3:-yes}"
  if [ -n "${!__var:-}" ]; then return 0; fi
  local __defchar="n"
  [ "$__default" = "yes" ] && __defchar="y"
  if ask_confirm "$__prompt" "$__defchar"; then
    printf -v "$__var" 'yes'
  else
    printf -v "$__var" 'no'
  fi
  export "$__var"
}

require_numeric(){
  local var="$1" label="$2"
  [[ "${!var}" =~ ^[0-9]+$ ]] || die "Значение параметра $label ('${!var}') должно быть числом. Проверьте .env."
}

require_match(){
  local var="$1" regex="$2" label="$3"
  [[ "${!var}" =~ $regex ]] || die "Некорректное значение параметра $label: '${!var}'."
}

# Общий регэксп для проверки домена (используется и для корневого домена, и для
# всех поддоменов, которые пользователь вводит сам — панель, подписка, Reality,
# Hysteria2). Скрипт НИКОГДА не придумывает домены сам: каждый из них должен
# быть явно введён пользователем (через .env/config.html либо в терминале).
DOMAIN_REGEX='^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$'

# check_domain_hint <domain> <label> — не блокирует установку, только предупреждает,
# если введённый домен не похож на поддомен корневого домена (частая опечатка).
check_domain_hint(){
  local domain="$1" label="$2"
  if [ "$domain" != "$ROOT_DOMAIN" ] && [[ "$domain" != *".${ROOT_DOMAIN}" ]]; then
    warn "$label ('$domain') не выглядит как поддомен $ROOT_DOMAIN — проверьте, не опечатка ли это. Если это осознанный выбор (другой домен), можно игнорировать."
  fi
}

# check_not_self_duplicated <value> <label> — ловит частый случай, когда терминал
# (при вставке текста) вставляет значение дважды подряд без разделителя, например
# "ru-test.example.comru-test.example.com". Такое значение технически проходит
# как валидный домен по регэкспу, но приводит к рассинхронизации DNS/сертификата
# дальше по скрипту — лучше остановиться сразу с понятной причиной.
check_not_self_duplicated(){
  local val="$1" label="$2" n half
  n=${#val}
  if (( n > 0 && n % 2 == 0 )); then
    half=$((n/2))
    if [ "${val:0:half}" = "${val:half}" ]; then
      die "Значение параметра $label выглядит задвоенным: '$val'. Похоже, текст вставился в терминал дважды подряд. Запустите скрипт заново и введите это значение один раз (или вставьте его без повторного нажатия)."
    fi
  fi
}

collect_common_answers(){
  echo "Какая роль этого сервера?"
  echo "  1) Входной сервер (Россия) — принимает клиентов"
  echo "  2) Выходной сервер (exit-нода, любая страна) — выпускает трафик в интернет"
  if [ -z "${ROLE:-}" ]; then
    local choice
    while :; do
      flush_tty_input
      read -r -p "Введите 1 или 2: " choice </dev/tty
      choice=$(strip_cr "$choice")
      case "$choice" in
        1) ROLE="input"; break ;;
        2) ROLE="exit"; break ;;
        *) echo "  Введите 1 или 2." ;;
      esac
    done
    export ROLE
  else
    case "$ROLE" in
      input|1) ROLE="input" ;;
      exit|2) ROLE="exit" ;;
      *) die "Некорректное значение ROLE в .env: '$ROLE' (ожидается input или exit)." ;;
    esac
    export ROLE
    log "Роль сервера из .env: $ROLE"
  fi
  echo

  # Спрашиваем токен ПЕРЕД корневым доменом: корневой домен нужен только для
  # поиска зоны в Cloudflare API. Если токена нет (DNS уже настроен вручную) —
  # корневой домен скрипту вообще не нужен, лишний вопрос не задаём.
  #
  # Если .env не был загружен вообще — это чисто интерактивный запуск в терминале,
  # и токен имеет смысл спросить явно. Если .env загружен (даже если в нём
  # CF_API_TOKEN оставлен пустым намеренно, через config.html) — пустое значение
  # НЕ переспрашиваем: пустой токен в .env означает осознанный выбор "DNS уже
  # настроен вручную", а не "забыли ответить".
  if [ -z "${CF_API_TOKEN:-}" ] && [ "$ENV_FILE_LOADED" != "1" ]; then
    echo
    echo "Cloudflare API Token нужен, только если хотите, чтобы скрипт сам создавал"
    echo "A-записи в Cloudflare. Если поддомены (панель/подписка/направления) уже"
    echo "созданы вами и указывают на IP этого сервера — просто нажмите Enter:"
    echo "скрипт не будет трогать DNS и получит сертификаты через HTTP-01 (порт 80)."
    while :; do
      flush_tty_input
      read -r -s -p "Cloudflare API Token (Enter — пропустить, DNS уже настроен вручную): " CF_API_TOKEN </dev/tty
      echo
      CF_API_TOKEN=$(strip_cr "$CF_API_TOKEN")
      # Настоящий токен Cloudflare никогда не содержит точек/пробелов — если они
      # есть, скорее всего сюда случайно попал домен или другой текст.
      if [ -n "$CF_API_TOKEN" ] && [[ "$CF_API_TOKEN" == *[.\ ]* ]]; then
        echo "  Это похоже на домен или текст, а не на Cloudflare API Token (в токене не"
        echo "  бывает точек/пробелов). Проверьте и введите заново, либо просто нажмите Enter,"
        echo "  чтобы пропустить и настраивать DNS вручную."
        continue
      fi
      break
    done
    export CF_API_TOKEN
  fi

  if [ -n "${CF_API_TOKEN:-}" ]; then
    DNS_MODE="cloudflare"
    ask ROOT_DOMAIN "Корневой домен (нужен, чтобы найти зону в Cloudflare, например example.com)" "" "$DOMAIN_REGEX" "Введите корректный домен, например example.com"
    if [ -z "${CF_ZONE_ID:-}" ] && [ "$ENV_FILE_LOADED" != "1" ]; then
      ask CF_ZONE_ID "Zone ID Cloudflare для $ROOT_DOMAIN (Enter — определить автоматически)" "" '^[a-zA-Z0-9_-]*$' "Zone ID обычно состоит из букв, цифр, - и _."
    fi
  else
    DNS_MODE="manual"
    ROOT_DOMAIN="${ROOT_DOMAIN:-}"
    info "Cloudflare API Token не указан — DNS считается уже настроенным вручную. Сертификаты будут выпущены через HTTP-01, без обращения к Cloudflare API. Корневой домен отдельно не спрашиваем — вводите сразу полные домены ниже."
  fi
  export DNS_MODE

  # Для примеров в подсказках — если корневой домен не спрашивали (ручной DNS),
  # используем нейтральный пример, реального значения это не требует.
  local _example_domain="${ROOT_DOMAIN:-example.com}"

  echo
  echo "Домены для панели и подписки нужно указать самостоятельно, полностью —"
  echo "скрипт НИЧЕГО не придумывает и не создаёт поддомены сам, чтобы случайно"
  echo "не задеть то, что у вас уже может быть настроено на этом домене."
  ask PANEL_DOMAIN "Домен для панели управления (например panel.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен, например panel.$_example_domain"
  ask SUB_DOMAIN "Домен для страницы подписки (например sub.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен, например sub.$_example_domain"

  ask SSH_PORT "Порт SSH" "22" '^[0-9]{2,5}$' "Введите номер порта (число)."
  ask PORT_RANGE_START "Начало диапазона портов для Reality/Hysteria2" "10000" '^[0-9]{4,5}$' "Введите число."
  ask PORT_RANGE_END "Конец диапазона портов для Reality/Hysteria2" "60000" '^[0-9]{4,5}$' "Введите число."

  # Значения могли прийти из .env без интерактивной валидации — проверяем отдельно.
  if [ -n "$ROOT_DOMAIN" ]; then
    require_match ROOT_DOMAIN "$DOMAIN_REGEX" "ROOT_DOMAIN"
    check_not_self_duplicated "$ROOT_DOMAIN" "ROOT_DOMAIN"
  fi
  require_match PANEL_DOMAIN "$DOMAIN_REGEX" "PANEL_DOMAIN"
  require_match SUB_DOMAIN "$DOMAIN_REGEX" "SUB_DOMAIN"
  require_numeric SSH_PORT "SSH_PORT"
  require_numeric PORT_RANGE_START "PORT_RANGE_START"
  require_numeric PORT_RANGE_END "PORT_RANGE_END"
  [ "$PORT_RANGE_END" -gt "$PORT_RANGE_START" ] || die "PORT_RANGE_END должен быть больше PORT_RANGE_START."
  check_not_self_duplicated "$PANEL_DOMAIN" "PANEL_DOMAIN"
  check_not_self_duplicated "$SUB_DOMAIN" "SUB_DOMAIN"
  if [ -n "$ROOT_DOMAIN" ]; then
    check_domain_hint "$PANEL_DOMAIN" "PANEL_DOMAIN"
    check_domain_hint "$SUB_DOMAIN" "SUB_DOMAIN"
  fi
}

collect_input_role_answers(){
  ask EXIT_COUNT "Сколько выходных направлений будет подключено к этому входу" "1" '^[0-9]+$' "Введите целое число."
  require_numeric EXIT_COUNT "EXIT_COUNT"
  [ "$EXIT_COUNT" -ge 1 ] || die "EXIT_COUNT должен быть не меньше 1."
  ask_yesno HYSTERIA_ENABLED "Создавать Hysteria2 inbound на каждое направление (в дополнение к Reality)?" "yes"
  ask_yesno WIREGUARD_ENABLED "Создать дополнительно WireGuard inbound?" "no"

  local _example_domain="${ROOT_DOMAIN:-example.com}"
  echo
  echo "Для каждого направления домены (Reality и, если включена, Hysteria2) нужно"
  echo "указать самостоятельно, полностью — скрипт их не придумывает."
  local i
  for ((i=1; i<=EXIT_COUNT; i++)); do
    local varname="EXIT_LABEL_${i}"
    if [ -z "${!varname:-}" ]; then
      ask "$varname" "Метка направления №$i (страна/название, только для примечаний)" "Направление $i" '' ""
    fi
    local fake_var="DIR_${i}_FAKE_DOMAIN"
    ask "$fake_var" "Домен-заглушка Reality для направления №$i (например de1.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен."
    check_not_self_duplicated "${!fake_var}" "$fake_var"
    [ -n "$ROOT_DOMAIN" ] && check_domain_hint "${!fake_var}" "$fake_var"
    if [ "$HYSTERIA_ENABLED" = "yes" ]; then
      local hy_var="DIR_${i}_HY_DOMAIN"
      ask "$hy_var" "Домен для Hysteria2 направления №$i (например de1-hy.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен."
      check_not_self_duplicated "${!hy_var}" "$hy_var"
      [ -n "$ROOT_DOMAIN" ] && check_domain_hint "${!hy_var}" "$hy_var"
    fi
  done
}

collect_exit_role_answers(){
  ask EXIT_SELF_LABEL "Метка этого exit-сервера (страна/название, для примечаний)" "Exit" '' ""
  ask_yesno EXIT_HYSTERIA_ENABLED "Создать на этой exit-ноде ещё и Hysteria2 inbound?" "no"

  local _example_domain="${ROOT_DOMAIN:-example.com}"
  echo
  echo "Домены (Reality и, если включена, Hysteria2) нужно указать самостоятельно,"
  echo "полностью — скрипт их не придумывает."
  ask FAKE_DOMAIN "Домен-заглушка Reality для этого exit-сервера (например exit1.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен."
  check_not_self_duplicated "$FAKE_DOMAIN" "FAKE_DOMAIN"
  [ -n "$ROOT_DOMAIN" ] && check_domain_hint "$FAKE_DOMAIN" "FAKE_DOMAIN"
  if [ "$EXIT_HYSTERIA_ENABLED" = "yes" ]; then
    ask HY_DOMAIN "Домен для Hysteria2 этого exit-сервера (например exit1-hy.$_example_domain)" "" "$DOMAIN_REGEX" "Введите корректный домен."
    check_not_self_duplicated "$HY_DOMAIN" "HY_DOMAIN"
    [ -n "$ROOT_DOMAIN" ] && check_domain_hint "$HY_DOMAIN" "HY_DOMAIN"
  fi
}

check_unique_domains(){
  local all_domains=("$PANEL_DOMAIN" "$SUB_DOMAIN")
  if [ "$ROLE" = "input" ]; then
    local i
    for ((i=1; i<=EXIT_COUNT; i++)); do
      local fv="DIR_${i}_FAKE_DOMAIN" hv="DIR_${i}_HY_DOMAIN"
      all_domains+=("${!fv}")
      [ -n "${!hv:-}" ] && all_domains+=("${!hv}")
    done
  else
    all_domains+=("$FAKE_DOMAIN")
    [ -n "${HY_DOMAIN:-}" ] && all_domains+=("$HY_DOMAIN")
  fi

  local seen=" " d
  for d in "${all_domains[@]}"; do
    if [[ "$seen" == *" $d "* ]]; then
      die "Домен '$d' указан дважды среди PANEL_DOMAIN/SUB_DOMAIN/доменов направлений. Каждый домен должен быть уникальным — иначе один и тот же сертификат/сайт будет использован для двух разных целей. Исправьте .env и запустите снова."
    fi
    seen="$seen $d "
  done
}

confirm_and_summarize(){
  echo
  echo "------------------------------------------------------------"
  echo "Проверьте параметры перед началом установки:"
  echo "  Роль:            $([ "$ROLE" = "input" ] && echo "Входной сервер (Россия)" || echo "Выходной сервер (exit)")"
  echo "  Домен:           ${ROOT_DOMAIN:-(не указан — ручной DNS)}"
  if [ "$DNS_MODE" = "cloudflare" ]; then
    echo "  DNS:             через Cloudflare API (Token: $(mask_secret "$CF_API_TOKEN"))"
  else
    echo "  DNS:             настроен вручную (без Cloudflare API, сертификаты через HTTP-01)"
  fi
  echo "  Домен панели:    $PANEL_DOMAIN"
  echo "  Домен подписки:  $SUB_DOMAIN"
  echo "  SSH порт:        $SSH_PORT"
  echo "  Диапазон портов: $PORT_RANGE_START-$PORT_RANGE_END"
  if [ "$ROLE" = "input" ]; then
    echo "  Направлений:     $EXIT_COUNT"
    local i varname fv hv
    for ((i=1; i<=EXIT_COUNT; i++)); do
      varname="EXIT_LABEL_${i}"; fv="DIR_${i}_FAKE_DOMAIN"; hv="DIR_${i}_HY_DOMAIN"
      echo "    - Направление $i: ${!varname}"
      echo "        Reality:   ${!fv}"
      [ -n "${!hv:-}" ] && echo "        Hysteria2: ${!hv}"
    done
    echo "  Hysteria2:       $HYSTERIA_ENABLED"
    echo "  WireGuard:       $WIREGUARD_ENABLED"
  else
    echo "  Метка exit:      $EXIT_SELF_LABEL"
    echo "  Reality домен:   $FAKE_DOMAIN"
    echo "  Hysteria2:       $EXIT_HYSTERIA_ENABLED"
    [ -n "${HY_DOMAIN:-}" ] && echo "  Hysteria2 домен: $HY_DOMAIN"
  fi
  echo "------------------------------------------------------------"
  if ! ask_confirm "Продолжить установку с этими параметрами?" "y"; then
    echo "Установка отменена пользователем."
    exit 0
  fi
  echo
}

# =============================================================================
# Пакеты
# =============================================================================

install_packages(){
  log "Обновляю списки пакетов и устанавливаю зависимости (это может занять несколько минут)..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >> "$LOG_FILE" 2>&1 || die "Не удалось выполнить apt-get update. Смотрите $LOG_FILE"
  apt-get install -y \
    curl wget socat cron ufw fail2ban nginx-extras jq qrencode \
    openssl uuid-runtime dnsutils wireguard-tools tar unzip iproute2 \
    >> "$LOG_FILE" 2>&1 || die "Не удалось установить пакеты через apt-get. Смотрите $LOG_FILE"
  systemctl enable --now cron >> "$LOG_FILE" 2>&1 || true
  log "Пакеты установлены."
}

# =============================================================================
# Cloudflare API
# =============================================================================

cf_api(){
  local method="$1" path="$2" data="${3:-}"
  if [ -n "$data" ]; then
    curl -sS -X "$method" "https://api.cloudflare.com/client/v4${path}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}" \
      -H "Content-Type: application/json" \
      --data "$data"
  else
    curl -sS -X "$method" "https://api.cloudflare.com/client/v4${path}" \
      -H "Authorization: Bearer ${CF_API_TOKEN}" \
      -H "Content-Type: application/json"
  fi
}

resolve_cf_zone(){
  if [ -z "${CF_ZONE_ID:-}" ]; then
    log "Определяю Zone ID Cloudflare для домена $ROOT_DOMAIN..."
    local resp ok
    resp=$(cf_api GET "/zones?name=${ROOT_DOMAIN}")
    ok=$(echo "$resp" | jq -r '.success // false')
    [ "$ok" = "true" ] || die "Cloudflare API вернул ошибку при поиске зоны: $(echo "$resp" | jq -c '.errors')"
    CF_ZONE_ID=$(echo "$resp" | jq -r '.result[0].id // empty')
    [ -n "$CF_ZONE_ID" ] || die "Не удалось найти зону Cloudflare для домена $ROOT_DOMAIN. Проверьте, что домен добавлен в Cloudflare и токен имеет доступ к нему."
    export CF_ZONE_ID
  fi
  log "Zone ID: $CF_ZONE_ID"

  local zresp
  zresp=$(cf_api GET "/zones/${CF_ZONE_ID}")
  CF_ACCOUNT_ID=$(echo "$zresp" | jq -r '.result.account.id // empty')
  export CF_ACCOUNT_ID
}

cf_upsert_a_record(){
  local name="$1" ip="$2"
  local resp existing_id existing_ip ok
  resp=$(cf_api GET "/zones/${CF_ZONE_ID}/dns_records?type=A&name=${name}")
  ok=$(echo "$resp" | jq -r '.success // false')
  [ "$ok" = "true" ] || die "Cloudflare API вернул ошибку при проверке DNS-записи $name: $(echo "$resp" | jq -c '.errors')"
  existing_id=$(echo "$resp" | jq -r '.result[0].id // empty')
  existing_ip=$(echo "$resp" | jq -r '.result[0].content // empty')

  # Домен вводит пользователь сам, поэтому есть шанс, что он уже существует и
  # используется чем-то другим (например уже работающим сервером). Прежде чем
  # молча перезаписать A-запись на другой IP, спрашиваем явное подтверждение —
  # это единственное место, где скрипт трогает уже существующие DNS-данные.
  if [ -n "$existing_id" ] && [ -n "$existing_ip" ] && [ "$existing_ip" != "$ip" ]; then
    warn "У домена $name уже есть A-запись на Cloudflare: $existing_ip (нужно: $ip)."
    echo
    echo "  Домен:        $name"
    echo "  Сейчас указывает на: $existing_ip"
    echo "  Нужно указать на:    $ip (этот сервер)"
    echo "  Если этот домен уже где-то реально используется — перезапись сломает то,"
    echo "  что на нём сейчас работает."
    if ! ask_confirm "Перезаписать A-запись $name на $ip?" "n"; then
      die "Остановлено пользователем, чтобы не перезаписывать существующую DNS-запись $name. Укажите другой домен в .env/config.html или подтвердите перезапись при повторном запуске."
    fi
  fi

  local payload
  payload=$(jq -n --arg name "$name" --arg ip "$ip" '{type:"A", name:$name, content:$ip, ttl:300, proxied:false}')

  if [ -n "$existing_id" ]; then
    resp=$(cf_api PUT "/zones/${CF_ZONE_ID}/dns_records/${existing_id}" "$payload")
  else
    resp=$(cf_api POST "/zones/${CF_ZONE_ID}/dns_records" "$payload")
  fi
  ok=$(echo "$resp" | jq -r '.success // false')
  if [ "$ok" != "true" ]; then
    die "Не удалось создать/обновить DNS A-запись для $name: $(echo "$resp" | jq -c '.errors')"
  fi
  info "DNS A-запись готова: $name -> $ip"
}

# ensure_dns_record <domain> <ip> — вызывается вместо прямого cf_upsert_a_record
# везде, где скрипту нужна A-запись для очередного домена. Если Cloudflare API
# Token не задан (DNS_MODE=manual), считаем, что пользователь уже сам направил
# домен на IP этого сервера, и ничего не трогаем через API.
ensure_dns_record(){
  local name="$1" ip="$2"
  if [ "$DNS_MODE" = "cloudflare" ]; then
    cf_upsert_a_record "$name" "$ip"
  else
    info "DNS_MODE=manual — пропускаю Cloudflare API для $name. Предполагается, что A-запись уже настроена вручную на $ip."
  fi
}

detect_public_ip(){
  if [ -n "${PUBLIC_IP:-}" ]; then return; fi
  PUBLIC_IP=$(curl -fsS -4 https://ifconfig.me 2>/dev/null || true)
  if [ -z "$PUBLIC_IP" ]; then PUBLIC_IP=$(curl -fsS -4 https://icanhazip.com 2>/dev/null | tr -d '[:space:]' || true); fi
  if [ -z "$PUBLIC_IP" ]; then PUBLIC_IP=$(curl -fsS -4 https://api.ipify.org 2>/dev/null || true); fi
  [ -n "$PUBLIC_IP" ] || die "Не удалось определить внешний IP-адрес сервера. Проверьте интернет-соединение сервера."
  export PUBLIC_IP
  log "Внешний IP сервера: $PUBLIC_IP"
}

# =============================================================================
# acme.sh
# =============================================================================

setup_acme(){
  if [ ! -x "$ACME_HOME/acme.sh" ]; then
    log "Устанавливаю acme.sh..."
    # ROOT_DOMAIN может быть не задан (ручной DNS без Cloudflare) — тогда берём
    # домен панели, он есть всегда. Это просто email для уведомлений Let's Encrypt,
    # реальная доставляемость не требуется.
    curl -s https://get.acme.sh | sh -s email="admin@${ROOT_DOMAIN:-$PANEL_DOMAIN}" >> "$LOG_FILE" 2>&1 \
      || die "Не удалось установить acme.sh. Смотрите $LOG_FILE"
  else
    info "acme.sh уже установлен."
  fi
  "$ACME_HOME/acme.sh" --set-default-ca --server letsencrypt >> "$LOG_FILE" 2>&1 || true

  if [ "$DNS_MODE" = "cloudflare" ]; then
    export CF_Token="$CF_API_TOKEN"
    export CF_Zone_ID="$CF_ZONE_ID"
    [ -n "${CF_ACCOUNT_ID:-}" ] && export CF_Account_ID="$CF_ACCOUNT_ID"
  fi
}

issue_cert(){
  # issue_cert <domain>  -> кладёт fullchain.pem/privkey.pem в $CERTS_DIR/<domain>/
  local domain="$1"
  local out_dir="$CERTS_DIR/$domain"
  if [ -s "$out_dir/fullchain.pem" ] && [ -s "$out_dir/privkey.pem" ]; then
    info "Сертификат для $domain уже есть, пропускаю выпуск."
    return 0
  fi
  mkdir -p "$out_dir"
  local issued=0
  if [ "$DNS_MODE" = "cloudflare" ]; then
    log "Выпускаю сертификат Let's Encrypt для $domain (DNS-01 через Cloudflare)..."
    "$ACME_HOME/acme.sh" --issue --dns dns_cf -d "$domain" --keylength ec-256 >> "$LOG_FILE" 2>&1 && issued=1
  else
    log "Выпускаю сертификат Let's Encrypt для $domain (HTTP-01, порт 80, DNS настроен вручную)..."
    "$ACME_HOME/acme.sh" --issue --standalone -d "$domain" --httpport 80 --keylength ec-256 >> "$LOG_FILE" 2>&1 && issued=1
  fi
  if [ "$issued" != "1" ]; then
    if [ "$DNS_MODE" = "manual" ]; then
      warn "Не удалось выпустить сертификат для $domain через HTTP-01 (см. $LOG_FILE). Проверьте, что домен уже указывает на $PUBLIC_IP и что порт 80 доступен снаружи. Домен будет пропущен."
    else
      warn "Не удалось выпустить сертификат для $domain (см. $LOG_FILE). Домен будет пропущен."
    fi
    return 1
  fi
  "$ACME_HOME/acme.sh" --install-cert -d "$domain" --ecc \
    --fullchain-file "$out_dir/fullchain.pem" \
    --key-file "$out_dir/privkey.pem" \
    --reloadcmd "systemctl reload nginx || true; systemctl restart x-ui || true" \
    >> "$LOG_FILE" 2>&1 \
    || { warn "Не удалось установить сертификат для $domain."; return 1; }
  log "Сертификат для $domain готов."
}

# =============================================================================
# Генератор текста-заполнителя для сайтов-заглушек (имена, e-mail, цвета)
# =============================================================================
# Важно: слова из SUBDOMAIN_WORDS используются ТОЛЬКО для косметического текста
# на сайте-заглушке (вымышленное название компании, вымышленный e-mail в футере)
# и никогда не становятся реальными доменами — все настоящие домены (панель,
# подписка, Reality, Hysteria2) пользователь вводит сам в collect_*_answers().

SUBDOMAIN_WORDS=(harbor meadow cedar willow quartz amber coral ember birch canyon delta fable glade thistle brook ridge plaza forge haven orchid lumen granite timber alder maple linden violet copper bronze marble slate onyx opal jasper flint moss fern reed heron falcon otter badger lynx wren finch swift plume drift haze mist dune shoal cove inlet strand grove hollow paper stone river cloud spark trail anchor beacon)
USED_LABELS=" ${USED_LABELS:-} "

gen_label(){
  local word n label tries=0
  while :; do
    tries=$((tries+1))
    word=${SUBDOMAIN_WORDS[$((RANDOM % ${#SUBDOMAIN_WORDS[@]}))]}
    n=$((RANDOM % 90 + 10))
    if (( RANDOM % 2 == 0 )); then label="${word}${n}"; else label="${word}"; fi
    if [[ "$USED_LABELS" != *" $label "* ]]; then break; fi
    if (( tries > 300 )); then label="${word}${RANDOM}"; break; fi
  done
  USED_LABELS="$USED_LABELS $label "
  echo "$label"
}

ACCENT_PALETTES=(
  "#2f6f4f;#1d4a34"
  "#b5502a;#7a341b"
  "#3a5ba0;#213c74"
  "#7a4fae;#4f2f78"
  "#c98a2b;#8c5e15"
  "#2b7a86;#194f57"
  "#a13b5e;#6c2440"
)

CITIES=(Тверь Рязань Ярославль Калуга Псков Владимир Смоленск Вологда Курск Тула Berlin Hamburg Munich Leipzig Vienna Prague)

PARA_RU=(
  "Мы стараемся сочетать внимание к деталям с простым и понятным подходом к работе, чтобы результат нравился в первую очередь тем, для кого он создаётся."
  "Со временем список задач менялся, но базовый принцип остался прежним: сначала разобраться, что действительно нужно, и только потом переходить к делу."
  "Здесь нет ничего лишнего — только то, что реально помогает решить задачу быстро и без лишних вопросов."
  "Каждое обращение мы рассматриваем отдельно, потому что типовых решений на все случаи не бывает."
  "Небольшая команда позволяет держать качество под личным контролем на каждом этапе."
  "Мы ценим долгие отношения с теми, кто обращается не один раз, и стараемся этого не подводить."
  "Опыт складывался постепенно, через десятки похожих и непохожих друг на друга случаев."
  "Прозрачность в цене и сроках для нас важнее, чем красивые обещания на словах."
)

PARA_EN=(
  "We try to combine attention to detail with a straightforward approach, so the result speaks for itself rather than the promises around it."
  "The list of things we take on has changed over time, but the core idea stayed the same: understand the need first, then act."
  "There is nothing extra here — only what actually helps get the job done without unnecessary back and forth."
  "Every request is treated on its own terms, because there is rarely a single template that fits every case."
  "Staying small lets us keep an eye on quality at every step personally."
  "We value people who come back more than once, and we try hard not to let them down."
  "The experience here built up gradually, through dozens of cases that were alike in some ways and different in others."
  "Being upfront about price and timing matters more to us than sounding impressive."
)

pick_random(){ local -n arr="$1"; echo "${arr[$((RANDOM % ${#arr[@]}))]}"; }

# extract_embedded_templates — распаковывает 10 шаблонов сайтов-заглушек,
# зашитых прямо в этот файл, в $TEMPLATES_DIR. Благодаря этому setup.sh не
# зависит от соседней папки templates/ — весь установщик умещается в один файл,
# который достаточно скопировать на сервер и запустить.
extract_embedded_templates(){
  mkdir -p "$TEMPLATES_DIR"
  if [ -f "$TEMPLATES_DIR/site10.html" ]; then return 0; fi

  cat > "$TEMPLATES_DIR/site1.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — мастерская по ремонту техники</title>
<meta name="description" content="{{SITE_NAME}}: {{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:Georgia,'Times New Roman',serif;color:#2b2620;background:#faf7f2;line-height:1.6;}
  header{background:#2b2620;color:#f4ede1;padding:22px 6%;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;}
  header .logo{font-size:1.4rem;font-weight:bold;letter-spacing:1px;}
  header .logo span{color:var(--accent);}
  nav a{color:#f4ede1;text-decoration:none;margin-left:24px;font-size:0.95rem;}
  nav a:hover{color:var(--accent);}
  .hero{background:linear-gradient(135deg,var(--accent-dark),var(--accent));color:#fff;padding:80px 6%;text-align:center;}
  .hero h1{font-size:2.4rem;margin-bottom:14px;}
  .hero p{font-size:1.1rem;max-width:640px;margin:0 auto;opacity:0.95;}
  .section{padding:60px 6%;max-width:1000px;margin:0 auto;}
  .section h2{font-size:1.7rem;margin-bottom:24px;border-bottom:3px solid var(--accent);display:inline-block;padding-bottom:6px;}
  .cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:24px;margin-top:24px;}
  .card{background:#fff;border:1px solid #e6ddcd;border-radius:8px;padding:22px;}
  .card h3{color:var(--accent-dark);margin-bottom:8px;font-size:1.1rem;}
  .about p{margin-bottom:14px;}
  footer{background:#2b2620;color:#cfc4b0;text-align:center;padding:26px 6%;font-size:0.9rem;}
  .contacts{background:#f0e9dc;padding:50px 6%;}
  .contacts ul{list-style:none;}
  .contacts li{margin-bottom:8px;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}<span>.</span></div>
  <nav>
    <a href="#services">Услуги</a>
    <a href="#about">О нас</a>
    <a href="#contacts">Контакты</a>
  </nav>
</header>

<section class="hero">
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</section>

<section class="section" id="services">
  <h2>Наши услуги</h2>
  <div class="cards">
    <div class="card">
      <h3>Диагностика</h3>
      <p>Бесплатно определяем причину неисправности перед началом работ и согласуем стоимость заранее.</p>
    </div>
    <div class="card">
      <h3>Ремонт на месте</h3>
      <p>Выезжаем в удобное время, большинство типовых поломок устраняем в течение одного визита.</p>
    </div>
    <div class="card">
      <h3>Гарантия</h3>
      <p>На все выполненные работы и установленные запчасти предоставляется гарантия до 12 месяцев.</p>
    </div>
  </div>
</section>

<section class="section about" id="about">
  <h2>О мастерской</h2>
  <p>{{PARA1}}</p>
  <p>{{PARA2}}</p>
  <p>{{PARA3}}</p>
</section>

<section class="contacts" id="contacts">
  <h2>Контакты</h2>
  <ul>
    <li>Город: {{CITY}}</li>
    <li>Телефон: {{PHONE}}</li>
    <li>Email: {{EMAIL}}</li>
    <li>Режим работы: пн–сб, 9:00–19:00</li>
  </ul>
</section>

<footer>© {{YEAR}} {{SITE_NAME}}. Все права защищены.</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site2.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — личный блог</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:-apple-system,Segoe UI,Arial,sans-serif;color:#222;background:#fff;line-height:1.7;}
  .wrap{max-width:920px;margin:0 auto;padding:0 20px;}
  header{padding:40px 0 20px;border-bottom:1px solid #eee;}
  header h1{font-size:1.9rem;}
  header h1 a{color:#111;text-decoration:none;}
  header p{color:#777;margin-top:6px;}
  .layout{display:grid;grid-template-columns:2fr 1fr;gap:40px;padding:36px 0;}
  article.post{margin-bottom:38px;}
  article.post .date{color:var(--accent-dark);font-size:0.85rem;text-transform:uppercase;letter-spacing:0.5px;}
  article.post h2{margin:8px 0;font-size:1.35rem;}
  article.post h2 a{color:#151515;text-decoration:none;}
  article.post h2 a:hover{color:var(--accent);}
  article.post p{color:#444;}
  aside{border-left:1px solid #eee;padding-left:30px;}
  aside h3{font-size:1rem;margin-bottom:12px;color:#333;}
  aside ul{list-style:none;color:#555;font-size:0.92rem;}
  aside li{margin-bottom:10px;}
  .tag{display:inline-block;background:var(--accent);color:#fff;border-radius:20px;padding:3px 12px;font-size:0.78rem;margin:2px 4px 2px 0;}
  footer{border-top:1px solid #eee;padding:26px 0;color:#999;font-size:0.85rem;text-align:center;}
</style>
</head>
<body>
<div class="wrap">
  <header>
    <h1><a href="#">{{SITE_NAME}}</a></h1>
    <p>{{TAGLINE}}</p>
  </header>

  <div class="layout">
    <main>
      <article class="post">
        <div class="date">{{CITY}}</div>
        <h2><a href="#">Несколько мыслей о том, как всё начиналось</a></h2>
        <p>{{PARA1}}</p>
      </article>
      <article class="post">
        <div class="date">Заметка</div>
        <h2><a href="#">О привычках, которые остаются надолго</a></h2>
        <p>{{PARA2}}</p>
      </article>
      <article class="post">
        <div class="date">Заметка</div>
        <h2><a href="#">Короткая запись без особого повода</a></h2>
        <p>{{PARA3}}</p>
      </article>
    </main>
    <aside>
      <h3>Об авторе</h3>
      <ul>
        <li>{{SITE_NAME}}</li>
        <li>{{CITY}}</li>
        <li>{{EMAIL}}</li>
      </ul>
      <h3 style="margin-top:24px;">Темы</h3>
      <div>
        <span class="tag">заметки</span>
        <span class="tag">жизнь</span>
        <span class="tag">путешествия</span>
        <span class="tag">разное</span>
      </div>
    </aside>
  </div>

  <footer>© {{YEAR}} {{SITE_NAME}}</footer>
</div>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site3.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — freelance portfolio</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Helvetica Neue',Arial,sans-serif;background:#0f0f12;color:#eee;}
  .nav{position:sticky;top:0;background:#0f0f12ee;backdrop-filter:blur(6px);padding:20px 8%;display:flex;justify-content:space-between;border-bottom:1px solid #24242a;}
  .nav .brand{font-weight:700;letter-spacing:1px;}
  .nav a{color:#aaa;text-decoration:none;margin-left:26px;font-size:0.9rem;}
  .nav a:hover{color:var(--accent);}
  .hero{padding:110px 8% 80px;text-align:center;}
  .hero h1{font-size:2.6rem;background:linear-gradient(90deg,var(--accent),var(--accent-dark));-webkit-background-clip:text;background-clip:text;color:transparent;}
  .hero p{color:#999;max-width:600px;margin:16px auto 0;font-size:1.05rem;}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:20px;padding:0 8% 80px;}
  .tile{background:#17171b;border:1px solid #26262c;border-radius:10px;overflow:hidden;}
  .tile .thumb{height:140px;background:linear-gradient(135deg,var(--accent-dark),var(--accent));}
  .tile .info{padding:16px;}
  .tile h3{font-size:1rem;margin-bottom:6px;}
  .tile p{color:#999;font-size:0.85rem;}
  .about{padding:60px 8%;max-width:760px;}
  .about h2{margin-bottom:16px;color:var(--accent);}
  .about p{color:#bbb;margin-bottom:12px;}
  footer{padding:30px 8%;border-top:1px solid #24242a;color:#777;font-size:0.85rem;display:flex;justify-content:space-between;flex-wrap:wrap;gap:10px;}
</style>
</head>
<body>
<div class="nav">
  <div class="brand">{{SITE_NAME}}</div>
  <nav>
    <a href="#work">Work</a>
    <a href="#about">About</a>
    <a href="#contact">Contact</a>
  </nav>
</div>

<section class="hero">
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</section>

<section class="grid" id="work">
  <div class="tile"><div class="thumb"></div><div class="info"><h3>Brand identity</h3><p>Visual system for a small independent studio.</p></div></div>
  <div class="tile"><div class="thumb"></div><div class="info"><h3>Product landing</h3><p>Marketing page redesign with a focus on clarity.</p></div></div>
  <div class="tile"><div class="thumb"></div><div class="info"><h3>Editorial layout</h3><p>Typesetting and grid system for a print piece.</p></div></div>
</section>

<section class="about" id="about">
  <h2>About</h2>
  <p>{{PARA1}}</p>
  <p>{{PARA2}}</p>
</section>

<footer id="contact">
  <span>{{CITY}}</span>
  <span>{{EMAIL}}</span>
  <span>© {{YEAR}} {{SITE_NAME}}</span>
</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site4.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — магазин</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Trebuchet MS',Arial,sans-serif;background:#fdf9fb;color:#3a3140;}
  header{background:#fff;padding:18px 6%;display:flex;justify-content:space-between;align-items:center;box-shadow:0 1px 4px rgba(0,0,0,0.05);position:sticky;top:0;}
  header .logo{font-weight:700;font-size:1.3rem;color:var(--accent-dark);}
  header nav a{margin-left:22px;text-decoration:none;color:#6b5e73;font-size:0.92rem;}
  .banner{background:linear-gradient(120deg,var(--accent),var(--accent-dark));color:#fff;padding:60px 6%;text-align:center;}
  .banner h1{font-size:2.1rem;margin-bottom:10px;}
  .products{padding:50px 6%;}
  .products h2{margin-bottom:24px;text-align:center;color:var(--accent-dark);}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:22px;}
  .item{background:#fff;border-radius:12px;padding:18px;text-align:center;box-shadow:0 1px 6px rgba(0,0,0,0.06);}
  .item .pic{height:110px;border-radius:8px;background:linear-gradient(135deg,var(--accent),#fff);margin-bottom:12px;}
  .item h3{font-size:0.98rem;margin-bottom:6px;}
  .item .price{color:var(--accent-dark);font-weight:700;}
  .about{background:#fff;padding:50px 6%;}
  .about .box{max-width:700px;margin:0 auto;text-align:center;}
  footer{padding:26px 6%;text-align:center;color:#8a7d91;font-size:0.85rem;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}</div>
  <nav>
    <a href="#products">Каталог</a>
    <a href="#about">О магазине</a>
    <a href="#contacts">Контакты</a>
  </nav>
</header>

<section class="banner">
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</section>

<section class="products" id="products">
  <h2>Популярные товары</h2>
  <div class="grid">
    <div class="item"><div class="pic"></div><h3>Товар №1</h3><div class="price">от 990 ₽</div></div>
    <div class="item"><div class="pic"></div><h3>Товар №2</h3><div class="price">от 1 450 ₽</div></div>
    <div class="item"><div class="pic"></div><h3>Товар №3</h3><div class="price">от 690 ₽</div></div>
    <div class="item"><div class="pic"></div><h3>Товар №4</h3><div class="price">от 2 100 ₽</div></div>
  </div>
</section>

<section class="about" id="about">
  <div class="box">
    <h2>О нас</h2>
    <p>{{PARA1}}</p>
    <p style="margin-top:12px;">{{PARA2}}</p>
  </div>
</section>

<footer id="contacts">{{CITY}} · {{PHONE}} · {{EMAIL}} · © {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site5.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — consulting</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:Arial,Helvetica,sans-serif;color:#1c2530;background:#fff;}
  header{padding:22px 7%;display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #e7ecf1;}
  header .logo{font-weight:800;font-size:1.25rem;color:var(--accent-dark);}
  header nav a{margin-left:24px;color:#3a4a5c;text-decoration:none;font-size:0.92rem;}
  .hero{background:#f4f7fa;padding:90px 7%;display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:30px;}
  .hero .text{max-width:520px;}
  .hero h1{font-size:2.2rem;margin-bottom:14px;color:#16202c;}
  .hero p{color:#54606c;font-size:1.05rem;}
  .hero .badge{background:var(--accent);color:#fff;padding:10px 22px;border-radius:6px;display:inline-block;margin-top:22px;font-size:0.9rem;}
  .panel{width:260px;height:180px;border-radius:12px;background:linear-gradient(150deg,var(--accent),var(--accent-dark));}
  .services{padding:70px 7%;}
  .services h2{text-align:center;margin-bottom:34px;color:#16202c;}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:26px;}
  .card{border:1px solid #e7ecf1;border-radius:10px;padding:26px;}
  .card h3{color:var(--accent-dark);margin-bottom:10px;font-size:1.05rem;}
  .card p{color:#5a6772;font-size:0.92rem;}
  .quote{background:#f4f7fa;padding:60px 7%;text-align:center;}
  .quote blockquote{max-width:640px;margin:0 auto;font-size:1.15rem;color:#2c3a49;font-style:italic;}
  .quote cite{display:block;margin-top:16px;color:#8592a0;font-style:normal;font-size:0.88rem;}
  footer{padding:28px 7%;text-align:center;color:#8592a0;font-size:0.85rem;border-top:1px solid #e7ecf1;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}</div>
  <nav>
    <a href="#services">Services</a>
    <a href="#about">About</a>
    <a href="#contact">Contact</a>
  </nav>
</header>

<section class="hero">
  <div class="text">
    <h1>{{SITE_NAME}}</h1>
    <p>{{TAGLINE}}</p>
    <span class="badge">Free initial consultation</span>
  </div>
  <div class="panel"></div>
</section>

<section class="services" id="services">
  <h2>What we do</h2>
  <div class="grid">
    <div class="card"><h3>Strategy</h3><p>We help teams define priorities and cut through unnecessary complexity.</p></div>
    <div class="card"><h3>Process review</h3><p>A structured look at how work actually gets done, and where it stalls.</p></div>
    <div class="card"><h3>Ongoing advisory</h3><p>Regular check-ins to keep decisions grounded and on schedule.</p></div>
  </div>
</section>

<section class="quote" id="about">
  <blockquote>
    {{PARA1}}
    <cite>{{SITE_NAME}}, {{CITY}}</cite>
  </blockquote>
</section>

<footer id="contact">{{CITY}} · {{EMAIL}} · © {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site6.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — фотостудия</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Segoe UI',Arial,sans-serif;background:#111;color:#f2f2f2;}
  header{padding:26px 7%;text-align:center;}
  header h1{font-size:1.8rem;letter-spacing:3px;text-transform:uppercase;}
  header p{color:#999;margin-top:8px;font-size:0.9rem;letter-spacing:1px;}
  .gallery{display:grid;grid-template-columns:repeat(3,1fr);gap:6px;padding:0 4%;}
  .gallery .photo{aspect-ratio:1/1;}
  .gallery .photo:nth-child(6n+1){background:linear-gradient(145deg,var(--accent),#000);}
  .gallery .photo:nth-child(6n+2){background:linear-gradient(145deg,var(--accent-dark),#222);}
  .gallery .photo:nth-child(6n+3){background:linear-gradient(215deg,var(--accent),#111);}
  .gallery .photo:nth-child(6n+4){background:linear-gradient(75deg,var(--accent-dark),#000);}
  .gallery .photo:nth-child(6n+5){background:linear-gradient(305deg,var(--accent),#1a1a1a);}
  .gallery .photo:nth-child(6n+0){background:linear-gradient(45deg,var(--accent-dark),#0a0a0a);}
  .about{max-width:700px;margin:70px auto;padding:0 6%;text-align:center;}
  .about h2{color:var(--accent);margin-bottom:16px;letter-spacing:1px;}
  .about p{color:#ccc;margin-bottom:12px;line-height:1.7;}
  .contacts{text-align:center;padding:50px 6% 70px;color:#aaa;}
  .contacts a{color:var(--accent);text-decoration:none;}
  footer{text-align:center;padding:20px;color:#555;font-size:0.8rem;border-top:1px solid #222;}
</style>
</head>
<body>
<header>
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</header>

<div class="gallery">
  <div class="photo"></div><div class="photo"></div><div class="photo"></div>
  <div class="photo"></div><div class="photo"></div><div class="photo"></div>
</div>

<section class="about">
  <h2>О студии</h2>
  <p>{{PARA1}}</p>
  <p>{{PARA2}}</p>
</section>

<section class="contacts">
  {{CITY}} · <a href="mailto:{{EMAIL}}">{{EMAIL}}</a> · {{PHONE}}
</section>

<footer>© {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site7.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — кафе</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Palatino Linotype',Georgia,serif;background:#fbf3e7;color:#3d2b1f;}
  header{background:var(--accent-dark);color:#fff8ee;padding:20px 6%;display:flex;justify-content:space-between;align-items:center;}
  header .logo{font-size:1.4rem;font-weight:bold;}
  header nav a{color:#fff8ee;text-decoration:none;margin-left:22px;font-size:0.9rem;}
  .hero{padding:70px 6%;text-align:center;background:#fff8ee;}
  .hero h1{font-size:2.2rem;color:var(--accent-dark);}
  .hero p{color:#7a5c46;margin-top:10px;max-width:600px;margin-left:auto;margin-right:auto;}
  .menu{padding:60px 6%;max-width:760px;margin:0 auto;}
  .menu h2{text-align:center;color:var(--accent-dark);margin-bottom:30px;}
  .menu-item{display:flex;justify-content:space-between;border-bottom:1px dashed #d8c3a5;padding:12px 0;}
  .menu-item .name{font-weight:bold;}
  .menu-item .desc{display:block;color:#8a7360;font-size:0.85rem;font-weight:normal;}
  .menu-item .price{color:var(--accent);font-weight:bold;white-space:nowrap;}
  .about{background:#fff8ee;padding:60px 6%;text-align:center;}
  .about .box{max-width:680px;margin:0 auto;}
  footer{background:var(--accent-dark);color:#f2e2cd;text-align:center;padding:24px 6%;font-size:0.85rem;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}</div>
  <nav>
    <a href="#menu">Меню</a>
    <a href="#about">О нас</a>
    <a href="#contacts">Контакты</a>
  </nav>
</header>

<section class="hero">
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</section>

<section class="menu" id="menu">
  <h2>Меню</h2>
  <div class="menu-item"><span><span class="name">Утренний сет</span><span class="desc">Круассан, сок, кофе на выбор</span></span><span class="price">450 ₽</span></div>
  <div class="menu-item"><span><span class="name">Домашний борщ</span><span class="desc">Подаётся со сметаной и чесночным хлебом</span></span><span class="price">390 ₽</span></div>
  <div class="menu-item"><span><span class="name">Салат с сезонными овощами</span><span class="desc">Лёгкий вариант к обеду</span></span><span class="price">320 ₽</span></div>
  <div class="menu-item"><span><span class="name">Фирменный десерт</span><span class="desc">Меняется в зависимости от сезона</span></span><span class="price">280 ₽</span></div>
</section>

<section class="about" id="about">
  <div class="box">
    <h2 style="color:var(--accent-dark);margin-bottom:14px;">О месте</h2>
    <p>{{PARA1}}</p>
  </div>
</section>

<footer id="contacts">{{CITY}} · {{PHONE}} · © {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site8.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — studio</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Century Gothic',Arial,sans-serif;background:#f5faf7;color:#1f2e26;}
  header{padding:22px 7%;display:flex;justify-content:space-between;align-items:center;}
  header .logo{font-weight:700;font-size:1.3rem;color:var(--accent-dark);}
  header nav a{margin-left:22px;text-decoration:none;color:#3d5347;font-size:0.9rem;}
  .hero{background:linear-gradient(120deg,var(--accent),var(--accent-dark));color:#fff;padding:80px 7%;text-align:center;}
  .hero h1{font-size:2.3rem;}
  .hero p{margin-top:12px;opacity:0.95;max-width:560px;margin-left:auto;margin-right:auto;}
  .schedule{padding:60px 7%;max-width:760px;margin:0 auto;}
  .schedule h2{text-align:center;margin-bottom:26px;color:var(--accent-dark);}
  table{width:100%;border-collapse:collapse;}
  th,td{padding:12px 10px;border-bottom:1px solid #d7e8de;text-align:left;font-size:0.92rem;}
  th{color:var(--accent-dark);}
  .about{padding:60px 7%;background:#fff;text-align:center;}
  .about .box{max-width:680px;margin:0 auto;}
  .about p{color:#3d5347;margin-bottom:10px;}
  footer{padding:26px 7%;text-align:center;color:#6d8578;font-size:0.85rem;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}</div>
  <nav>
    <a href="#schedule">Schedule</a>
    <a href="#about">About</a>
    <a href="#contact">Contact</a>
  </nav>
</header>

<section class="hero">
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</section>

<section class="schedule" id="schedule">
  <h2>Weekly classes</h2>
  <table>
    <tr><th>Day</th><th>Class</th><th>Time</th></tr>
    <tr><td>Monday</td><td>Morning flow</td><td>08:00</td></tr>
    <tr><td>Wednesday</td><td>Strength &amp; mobility</td><td>18:30</td></tr>
    <tr><td>Friday</td><td>Slow stretch</td><td>19:00</td></tr>
    <tr><td>Saturday</td><td>Open practice</td><td>10:00</td></tr>
  </table>
</section>

<section class="about" id="about">
  <div class="box">
    <h2 style="color:var(--accent-dark);margin-bottom:14px;">About the studio</h2>
    <p>{{PARA1}}</p>
    <p>{{PARA2}}</p>
  </div>
</section>

<footer id="contact">{{CITY}} · {{EMAIL}} · © {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site9.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — архитектурное бюро</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Arial Narrow',Arial,sans-serif;background:#fff;color:#141414;}
  header{padding:26px 7%;display:flex;justify-content:space-between;align-items:center;border-bottom:2px solid #141414;}
  header .logo{font-size:1.3rem;letter-spacing:2px;text-transform:uppercase;}
  header nav a{margin-left:24px;text-decoration:none;color:#141414;font-size:0.85rem;letter-spacing:1px;text-transform:uppercase;}
  header nav a:hover{color:var(--accent);}
  .hero{padding:90px 7%;}
  .hero h1{font-size:2.6rem;max-width:680px;line-height:1.2;}
  .hero span{color:var(--accent);}
  .hero p{margin-top:20px;color:#444;max-width:520px;}
  .portfolio{display:grid;grid-template-columns:repeat(3,1fr);gap:2px;background:#141414;}
  .portfolio .tile{aspect-ratio:4/3;background:#222;}
  .portfolio .tile:nth-child(odd){background:linear-gradient(160deg,var(--accent),#141414);}
  .portfolio .tile:nth-child(even){background:linear-gradient(200deg,var(--accent-dark),#000);}
  .about{padding:70px 7%;max-width:700px;}
  .about h2{margin-bottom:16px;letter-spacing:1px;text-transform:uppercase;font-size:1.2rem;}
  .about p{color:#333;margin-bottom:12px;}
  footer{padding:26px 7%;border-top:1px solid #eee;color:#777;font-size:0.85rem;display:flex;justify-content:space-between;flex-wrap:wrap;gap:10px;}
</style>
</head>
<body>
<header>
  <div class="logo">{{SITE_NAME}}</div>
  <nav>
    <a href="#portfolio">Проекты</a>
    <a href="#about">Бюро</a>
    <a href="#contacts">Контакты</a>
  </nav>
</header>

<section class="hero">
  <h1>{{TAGLINE}} <span>—</span></h1>
  <p>{{PARA1}}</p>
</section>

<div class="portfolio" id="portfolio">
  <div class="tile"></div><div class="tile"></div><div class="tile"></div>
  <div class="tile"></div><div class="tile"></div><div class="tile"></div>
</div>

<section class="about" id="about">
  <h2>О бюро</h2>
  <p>{{PARA2}}</p>
  <p>{{PARA3}}</p>
</section>

<footer id="contacts">
  <span>{{CITY}}</span>
  <span>{{EMAIL}}</span>
  <span>© {{YEAR}} {{SITE_NAME}}</span>
</footer>
</body>
</html>
XUI_TPL_EOF

  cat > "$TEMPLATES_DIR/site10.html" <<'XUI_TPL_EOF'
<!DOCTYPE html>
<html lang="{{LANG}}">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{{SITE_NAME}} — travel notes</title>
<meta name="description" content="{{TAGLINE}}">
<style>
  :root{ --accent:{{ACCENT}}; --accent-dark:{{ACCENT_DARK}}; }
  *{box-sizing:border-box;margin:0;padding:0;}
  body{font-family:'Verdana',Arial,sans-serif;background:#fff;color:#22292f;}
  header{padding:24px 7%;text-align:center;border-bottom:1px solid #eee;}
  header h1{font-size:1.7rem;color:var(--accent-dark);}
  header p{color:#7a8792;margin-top:6px;}
  .cover{background:linear-gradient(135deg,var(--accent),var(--accent-dark));height:220px;margin:0 7%;border-radius:14px;margin-top:30px;}
  .content{max-width:760px;margin:40px auto;padding:0 7%;}
  .content h2{color:var(--accent-dark);margin:28px 0 12px;font-size:1.3rem;}
  .content p{color:#3d454c;margin-bottom:12px;}
  .highlights{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:16px;margin-top:20px;}
  .highlights .item{background:#f4f7f9;border-radius:10px;padding:16px;}
  .highlights .item b{color:var(--accent-dark);display:block;margin-bottom:6px;}
  footer{padding:28px 7%;text-align:center;color:#8b96a0;font-size:0.85rem;border-top:1px solid #eee;margin-top:40px;}
</style>
</head>
<body>
<header>
  <h1>{{SITE_NAME}}</h1>
  <p>{{TAGLINE}}</p>
</header>

<div class="cover"></div>

<div class="content">
  <h2>Заметки о городе: {{CITY}}</h2>
  <p>{{PARA1}}</p>
  <p>{{PARA2}}</p>

  <div class="highlights">
    <div class="item"><b>Куда пойти</b>Небольшие улочки в центре стоит просто пройти пешком не спеша.</div>
    <div class="item"><b>Что попробовать</b>Локальная кухня раскрывается лучше всего в небольших семейных заведениях.</div>
    <div class="item"><b>Когда ехать</b>Межсезонье обычно спокойнее и приятнее по погоде.</div>
  </div>

  <h2>Немного личного</h2>
  <p>{{PARA3}}</p>
</div>

<footer>{{EMAIL}} · © {{YEAR}} {{SITE_NAME}}</footer>
</body>
</html>
XUI_TPL_EOF
}

USED_TEMPLATES=" ${USED_TEMPLATES:-} "
pick_unused_template(){
  local all=("$TEMPLATES_DIR"/site*.html) f base tries=0
  while :; do
    tries=$((tries+1))
    f="${all[$((RANDOM % ${#all[@]}))]}"
    base=$(basename "$f")
    if [[ "$USED_TEMPLATES" != *" $base "* ]]; then break; fi
    if (( tries > 200 )); then break; fi
  done
  USED_TEMPLATES="$USED_TEMPLATES $base "
  echo "$f"
}

random_hex_name(){ openssl rand -hex 4; }

# =============================================================================
# Рендер и деплой фейкового сайта
# =============================================================================

render_template(){
  local src="$1" dst="$2"
  local content
  content=$(<"$src")
  content=${content//'{{SITE_NAME}}'/$SITE_NAME}
  content=${content//'{{TAGLINE}}'/$TAGLINE}
  content=${content//'{{ACCENT}}'/$ACCENT}
  content=${content//'{{ACCENT_DARK}}'/$ACCENT_DARK}
  content=${content//'{{PARA1}}'/$PARA1}
  content=${content//'{{PARA2}}'/$PARA2}
  content=${content//'{{PARA3}}'/$PARA3}
  content=${content//'{{CITY}}'/$CITY}
  content=${content//'{{EMAIL}}'/$SITE_EMAIL}
  content=${content//'{{PHONE}}'/$PHONE}
  content=${content//'{{YEAR}}'/$YEAR}
  content=${content//'{{LANG}}'/$SITE_LANG}
  printf '%s' "$content" > "$dst"
}

deploy_fake_site(){
  # deploy_fake_site <domain>
  local domain="$1"
  local docroot="$WWW_ROOT/$domain"
  if [ -f "$docroot/index.html" ] && [ -f "$NGINX_AVAILABLE/$domain.conf" ]; then
    info "Фейковый сайт для $domain уже развёрнут, пропускаю."
    return 0
  fi
  log "Разворачиваю сайт-заглушку для $domain..."

  local tpl palette
  tpl=$(pick_unused_template)
  palette=$(pick_random ACCENT_PALETTES)

  SITE_NAME="$(pick_random CITIES) $(gen_label | sed 's/[0-9]*//g')"
  SITE_NAME="${SITE_NAME^}"
  TAGLINE="работаем честно и по делу"
  ACCENT="${palette%%;*}"
  ACCENT_DARK="${palette##*;}"
  CITY=$(pick_random CITIES)
  SITE_EMAIL="info@$(gen_label).net"
  PHONE="+7 900 $(( RANDOM % 900 + 100 ))-$(( RANDOM % 90 + 10 ))-$(( RANDOM % 90 + 10 ))"
  YEAR=$(date +%Y)
  if (( RANDOM % 2 == 0 )); then SITE_LANG="ru"; else SITE_LANG="en"; fi
  PARA1=$(pick_random PARA_RU); PARA2=$(pick_random PARA_RU); PARA3=$(pick_random PARA_RU)
  if [ "$SITE_LANG" = "en" ]; then PARA1=$(pick_random PARA_EN); PARA2=$(pick_random PARA_EN); PARA3=$(pick_random PARA_EN); fi

  mkdir -p "$docroot"
  render_template "$tpl" "$docroot/index.html"
  printf 'User-agent: *\nAllow: /\n' > "$docroot/robots.txt"

  cat > "$NGINX_AVAILABLE/$domain.conf" <<NGINXEOF
server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${domain};

    ssl_certificate     ${CERTS_DIR}/${domain}/fullchain.pem;
    ssl_certificate_key ${CERTS_DIR}/${domain}/privkey.pem;

    more_clear_headers Server;
    more_set_headers "Server: nginx";

    root ${docroot};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINXEOF

  ln -sf "$NGINX_AVAILABLE/$domain.conf" "$NGINX_ENABLED/$domain.conf"
  log "Сайт-заглушка для $domain готов (шаблон: $(basename "$tpl"))."
}

# =============================================================================
# Установка и настройка панели 3x-ui
# =============================================================================

install_3xui(){
  if [ -x "$XUI_INSTALL_DIR/x-ui" ]; then
    info "3x-ui уже установлен, пропускаю загрузку."
    return 0
  fi
  log "Устанавливаю панель 3x-ui (MHSanaei/3x-ui)..."
  echo "n" | bash <(curl -Ls "$XUI_INSTALL_SCRIPT_URL") >> "$LOG_FILE" 2>&1 \
    || die "Установка 3x-ui завершилась ошибкой. Смотрите $LOG_FILE"
  [ -x "$XUI_INSTALL_DIR/x-ui" ] || die "После установки не найден исполняемый файл $XUI_INSTALL_DIR/x-ui."
  log "3x-ui установлен."
}

configure_panel(){
  if [ -z "${PANEL_USER:-}" ]; then PANEL_USER="admin_$(random_hex_name)"; fi
  if [ -z "${PANEL_PASS:-}" ]; then PANEL_PASS="$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20)"; fi
  if [ -z "${PANEL_PORT:-}" ]; then PANEL_PORT=$(( RANDOM % 5000 + 20000 )); fi
  if [ -z "${PANEL_PATH:-}" ]; then PANEL_PATH="/$(openssl rand -hex 8)/"; fi

  log "Настраиваю панель 3x-ui (порт панели только на 127.0.0.1, наружу — через nginx)..."
  "$XUI_INSTALL_DIR/x-ui" setting \
    -username "$PANEL_USER" \
    -password "$PANEL_PASS" \
    -port "$PANEL_PORT" \
    -webBasePath "$PANEL_PATH" \
    -listenIP 127.0.0.1 \
    >> "$LOG_FILE" 2>&1 || die "Не удалось применить настройки панели через x-ui setting."

  if [ -z "${SUB_PORT:-}" ]; then SUB_PORT=$(( RANDOM % 5000 + 25000 )); fi
  if [ -z "${SUB_PATH:-}" ]; then SUB_PATH="/$(openssl rand -hex 8)/"; fi
  if ! "$XUI_INSTALL_DIR/x-ui" setting -subPort "$SUB_PORT" -subPath "$SUB_PATH" -subEnable true >> "$LOG_FILE" 2>&1; then
    warn "Не удалось настроить подписку (subscription) через 'x-ui setting -subPort/-subPath'. Настройте её вручную в панели: Settings -> Subscription Settings."
  fi

  systemctl restart x-ui >> "$LOG_FILE" 2>&1 || die "Не удалось перезапустить сервис x-ui."
  sleep 2
  systemctl is-active --quiet x-ui || die "Сервис x-ui не запустился после настройки. Проверьте: journalctl -u x-ui -n 50"

  PANEL_BASE_URL="http://127.0.0.1:${PANEL_PORT}${PANEL_PATH%/}"
  log "Панель настроена и запущена локально."
}

setup_panel_and_sub_domains(){
  ensure_dns_record "$PANEL_DOMAIN" "$PUBLIC_IP"
  ensure_dns_record "$SUB_DOMAIN" "$PUBLIC_IP"

  # Если сертификат не выпустился — не создаём для этого домена nginx-конфиг вообще:
  # он бы всё равно ссылался на несуществующий файл сертификата и валил "nginx -t"
  # (а вместе с ним и весь скрипт). Вместо падения — явное предупреждение и пропуск,
  # повторный запуск setup.sh подхватит домен, как только сертификат получится выпустить.
  local panel_cert_ok=1 sub_cert_ok=1
  if ! issue_cert "$PANEL_DOMAIN"; then
    panel_cert_ok=0
    warn "Без сертификата для $PANEL_DOMAIN панель наружу не публикуется. Проверьте DNS/Cloudflare токен/порт 80 и запустите setup.sh ещё раз."
  fi
  if ! issue_cert "$SUB_DOMAIN"; then
    sub_cert_ok=0
    warn "Без сертификата для $SUB_DOMAIN подписка наружу не публикуется. Проверьте DNS/Cloudflare токен/порт 80 и запустите setup.sh ещё раз."
  fi

  if [ "$panel_cert_ok" = "1" ]; then
    deploy_fake_site "$PANEL_DOMAIN"
    add_reverse_proxy_location "$PANEL_DOMAIN" "$PANEL_PATH" "127.0.0.1:${PANEL_PORT}"
  fi
  if [ "$sub_cert_ok" = "1" ]; then
    deploy_fake_site "$SUB_DOMAIN"
    add_reverse_proxy_location "$SUB_DOMAIN" "$SUB_PATH" "127.0.0.1:${SUB_PORT}"
  fi

  systemctl reload nginx >> "$LOG_FILE" 2>&1 || die "nginx не смог перечитать конфигурацию. Проверьте: nginx -t"
}

add_reverse_proxy_location(){
  local domain="$1" path="$2" upstream="$3"
  local conf="$NGINX_AVAILABLE/$domain.conf"
  local marker="# proxy-location:${path}"
  if grep -qF "$marker" "$conf" 2>/dev/null; then
    return 0
  fi
  # Вставляем location реверс-прокси перед последней закрывающей скобкой файла.
  local tmp
  tmp=$(mktemp)
  head -n -1 "$conf" > "$tmp"
  cat >> "$tmp" <<NGINXEOF
    ${marker}
    location ${path%/}/ {
        proxy_pass http://${upstream};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
NGINXEOF
  mv "$tmp" "$conf"
  nginx -t >> "$LOG_FILE" 2>&1 || die "Некорректная конфигурация nginx для $domain после добавления reverse-proxy. Проверьте $conf"
}

# =============================================================================
# Работа с Xray/3x-ui API
# =============================================================================

find_xray_bin(){
  if command -v xray >/dev/null 2>&1; then command -v xray; return; fi
  local f
  f=$(ls "$XUI_INSTALL_DIR"/bin/xray-linux-* 2>/dev/null | grep -v '\.dat$' | head -n1 || true)
  [ -n "$f" ] || die "Не найден исполняемый файл xray для генерации ключей Reality."
  echo "$f"
}

xui_login(){
  local cookie="$STATE_DIR/xui.cookie"
  rm -f "$cookie"
  local resp ok
  resp=$(curl -sS -c "$cookie" -X POST "${PANEL_BASE_URL}/login" \
    --data-urlencode "username=${PANEL_USER}" \
    --data-urlencode "password=${PANEL_PASS}")
  ok=$(echo "$resp" | jq -r '.success // false' 2>/dev/null || echo false)
  [ "$ok" = "true" ] || die "Не удалось авторизоваться в локальном API панели 3x-ui. Ответ: $resp"
}

xui_inbound_exists(){
  local remark="$1"
  local cookie="$STATE_DIR/xui.cookie"
  curl -sS -b "$cookie" "${PANEL_BASE_URL}/panel/api/inbounds/list" \
    | jq -e --arg r "$remark" '.obj[]? | select(.remark==$r)' >/dev/null 2>&1
}

xui_add_inbound(){
  local payload="$1" remark="$2"
  if xui_inbound_exists "$remark"; then
    info "Inbound «$remark» уже существует, пропускаю создание."
    return 0
  fi
  local cookie="$STATE_DIR/xui.cookie" resp ok
  resp=$(curl -sS -b "$cookie" -X POST "${PANEL_BASE_URL}/panel/api/inbounds/add" \
    -H "Content-Type: application/json" -d "$payload")
  ok=$(echo "$resp" | jq -r '.success // false' 2>/dev/null || echo false)
  if [ "$ok" != "true" ]; then
    warn "Не удалось создать inbound «$remark» через API панели. Ответ панели: $resp. Создайте его вручную через веб-интерфейс (см. /panel/api-docs на сервере) — все нужные для этого значения выведены в сводке ниже."
    return 1
  fi
  log "Inbound «$remark» создан."
}

create_reality_inbound(){
  # create_reality_inbound <port> <fake_domain> <remark> -> печатает "pubkey shortid uuid" в stdout (для сводки)
  local port="$1" domain="$2" remark="$3"
  local xray_bin keys priv pub shortid uuid
  xray_bin=$(find_xray_bin)
  keys=$("$xray_bin" x25519)
  priv=$(echo "$keys" | grep -i 'rivate' | awk '{print $NF}')
  pub=$(echo "$keys" | grep -i 'ublic' | awk '{print $NF}')
  shortid=$(openssl rand -hex 8)
  uuid=$(cat /proc/sys/kernel/random/uuid)

  local settings stream sniffing payload
  settings=$(jq -n '{clients:[], decryption:"none", fallbacks:[]}' | jq -c .)
  # Важно: здесь только серверные поля Xray-core realitySettings (show/dest/xver/
  # serverNames/privateKey/shortIds). Поля клиентской стороны (publicKey,
  # fingerprint, spiderX) сюда не входят — publicKey сервера выводится отдельно
  # в сводке и используется только при ручной настройке outbound на другом сервере.
  stream=$(jq -n --arg dest "127.0.0.1:443" --arg sn "$domain" --arg priv "$priv" --arg sid "$shortid" \
    '{network:"tcp", security:"reality", realitySettings:{show:false, dest:$dest, xver:0, serverNames:[$sn], privateKey:$priv, minClientVer:"", maxClientVer:"", maxTimeDiff:0, shortIds:[$sid]}}' | jq -c .)
  sniffing=$(jq -n '{enabled:true, destOverride:["http","tls","quic"], metadataOnly:false, routeOnly:false}' | jq -c .)

  payload=$(jq -n --arg remark "$remark" --argjson port "$port" --arg settings "$settings" --arg stream "$stream" --arg sniff "$sniffing" \
    '{up:0, down:0, total:0, remark:$remark, enable:true, expiryTime:0, listen:"", port:$port, protocol:"vless", settings:$settings, streamSettings:$stream, sniffing:$sniff}')

  xui_add_inbound "$payload" "$remark" || true
  echo "${pub}|${shortid}|${uuid}"
}

create_hysteria2_inbound(){
  # create_hysteria2_inbound <port> <domain> <remark>
  local port="$1" domain="$2" remark="$3"
  local cert="$CERTS_DIR/$domain/fullchain.pem" key="$CERTS_DIR/$domain/privkey.pem"
  local settings stream payload
  settings=$(jq -n '{clients:[], resolveHostFromUrl:false}' | jq -c .)
  stream=$(jq -n --arg cert "$cert" --arg key "$key" \
    '{network:"udp", security:"tls", tlsSettings:{certificates:[{certificateFile:$cert, keyFile:$key}], alpn:["h3"]}}' | jq -c .)
  payload=$(jq -n --arg remark "$remark" --argjson port "$port" --arg settings "$settings" --arg stream "$stream" \
    '{up:0, down:0, total:0, remark:$remark, enable:true, expiryTime:0, listen:"", port:$port, protocol:"hysteria2", settings:$settings, streamSettings:$stream, sniffing:{enabled:false,destOverride:[],metadataOnly:false,routeOnly:false}}')
  xui_add_inbound "$payload" "$remark" || true
}

create_wireguard_inbound(){
  local port="$1" remark="$2"
  local priv pub settings payload
  priv=$(wg genkey)
  pub=$(echo "$priv" | wg pubkey)
  settings=$(jq -n --arg sk "$priv" '{mtu:1420, secretKey:$sk, peers:[], kernelMode:false}' | jq -c .)
  payload=$(jq -n --arg remark "$remark" --argjson port "$port" --arg settings "$settings" \
    '{up:0, down:0, total:0, remark:$remark, enable:true, expiryTime:0, listen:"", port:$port, protocol:"wireguard", settings:$settings, streamSettings:"{\"network\":\"tcp\"}", sniffing:{enabled:false,destOverride:[],metadataOnly:false,routeOnly:false}}')
  xui_add_inbound "$payload" "$remark" || true
  echo "$pub"
}

# =============================================================================
# Порты
# =============================================================================

USED_PORTS=" ${USED_PORTS:-} "

pick_port(){
  local proto="$1" p tries=0
  while :; do
    tries=$((tries+1))
    if (( tries > 500 )); then die "Не удалось подобрать свободный порт в диапазоне ${PORT_RANGE_START}-${PORT_RANGE_END}."; fi
    p=$(( RANDOM % (PORT_RANGE_END - PORT_RANGE_START + 1) + PORT_RANGE_START ))
    if [[ "$USED_PORTS" == *" $p "* ]]; then continue; fi
    if [ "$proto" = "tcp" ]; then
      ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":${p}\$" && continue
    else
      ss -lun 2>/dev/null | awk '{print $4}' | grep -q ":${p}\$" && continue
    fi
    USED_PORTS="$USED_PORTS $p "
    echo "$p"
    return 0
  done
}

# =============================================================================
# Роли
# =============================================================================

declare -a SUMMARY_LINES=()
declare -a OPENED_TCP_PORTS=()
declare -a OPENED_UDP_PORTS=()

setup_role_input(){
  xui_login
  local i
  for ((i=1; i<=EXIT_COUNT; i++)); do
    local label_var="EXIT_LABEL_${i}"
    local label="${!label_var}"

    local dom_var="DIR_${i}_FAKE_DOMAIN" port_var="DIR_${i}_REALITY_PORT"
    if [ -z "${!port_var:-}" ]; then local _gp; _gp=$(pick_port tcp); printf -v "$port_var" '%s' "$_gp"; fi
    local fake_domain="${!dom_var}" reality_port="${!port_var}"

    ensure_dns_record "$fake_domain" "$PUBLIC_IP"
    if issue_cert "$fake_domain"; then
      deploy_fake_site "$fake_domain"
      systemctl reload nginx >> "$LOG_FILE" 2>&1 || true

      local remark="Reality — ${label}"
      local result pub shortid uuid
      result=$(create_reality_inbound "$reality_port" "$fake_domain" "$remark")
      pub="${result%%|*}"; shortid=$(echo "$result" | cut -d'|' -f2); uuid=$(echo "$result" | cut -d'|' -f3)
      OPENED_TCP_PORTS+=("$reality_port")

      SUMMARY_LINES+=("Направление «$label»: Reality на порту ${reality_port}, домен-заглушка https://${fake_domain}/, SNI=${fake_domain}, publicKey=${pub}, shortId=${shortid}")
    else
      warn "Направление «$label»: без сертификата для $fake_domain Reality-inbound не создан. Проверьте DNS/порт 80 и запустите setup.sh ещё раз."
      SUMMARY_LINES+=("Направление «$label»: Reality НЕ создан — не удалось выпустить сертификат для $fake_domain (см. предупреждения выше).")
    fi

    if [ "$HYSTERIA_ENABLED" = "yes" ]; then
      local hy_dom_var="DIR_${i}_HY_DOMAIN" hy_port_var="DIR_${i}_HY_PORT"
      if [ -z "${!hy_port_var:-}" ]; then local _ghp; _ghp=$(pick_port udp); printf -v "$hy_port_var" '%s' "$_ghp"; fi
      local hy_domain="${!hy_dom_var}" hy_port="${!hy_port_var}"

      ensure_dns_record "$hy_domain" "$PUBLIC_IP"
      if issue_cert "$hy_domain"; then
        deploy_fake_site "$hy_domain"
        systemctl reload nginx >> "$LOG_FILE" 2>&1 || true

        create_hysteria2_inbound "$hy_port" "$hy_domain" "Hysteria2 — ${label}"
        OPENED_UDP_PORTS+=("$hy_port")
        SUMMARY_LINES+=("Направление «$label»: Hysteria2 на UDP-порту ${hy_port}, домен ${hy_domain}")
      else
        warn "Направление «$label»: без сертификата для $hy_domain Hysteria2-inbound не создан. Проверьте DNS/порт 80 и запустите setup.sh ещё раз."
        SUMMARY_LINES+=("Направление «$label»: Hysteria2 НЕ создан — не удалось выпустить сертификат для $hy_domain (см. предупреждения выше).")
      fi
    fi
  done

  if [ "$WIREGUARD_ENABLED" = "yes" ]; then
    local wg_port_var="WG_PORT"
    if [ -z "${WG_PORT:-}" ]; then WG_PORT=$(pick_port udp); fi
    local wg_pub
    wg_pub=$(create_wireguard_inbound "$WG_PORT" "WireGuard")
    OPENED_UDP_PORTS+=("$WG_PORT")
    SUMMARY_LINES+=("WireGuard на UDP-порту ${WG_PORT}, публичный ключ сервера: ${wg_pub}")
  fi

  SUMMARY_LINES+=("")
  SUMMARY_LINES+=("Дальше вручную (в панели этого сервера):")
  SUMMARY_LINES+=("  1. На каждом выходном (exit) сервере создайте одного клиента — по одному на каждое направление.")
  SUMMARY_LINES+=("  2. Возьмите с exit-сервера: его IP, порт (обычно 8443), Reality publicKey, shortId, домен (SNI) и UUID созданного клиента.")
  SUMMARY_LINES+=("  3. На этом входном сервере создайте outbound (freedom/vless) в сторону exit-сервера с этими данными.")
  SUMMARY_LINES+=("  4. Укажите этот outbound как исходящий по умолчанию в правилах маршрутизации соответствующего направления.")
}

setup_role_exit(){
  xui_login

  if [ -z "${REALITY_PORT:-}" ]; then REALITY_PORT=8443; fi

  local remark="Reality — ${EXIT_SELF_LABEL}"

  ensure_dns_record "$FAKE_DOMAIN" "$PUBLIC_IP"
  if issue_cert "$FAKE_DOMAIN"; then
    deploy_fake_site "$FAKE_DOMAIN"
    systemctl reload nginx >> "$LOG_FILE" 2>&1 || true

    local result pub shortid uuid
    result=$(create_reality_inbound "$REALITY_PORT" "$FAKE_DOMAIN" "$remark")
    pub="${result%%|*}"; shortid=$(echo "$result" | cut -d'|' -f2); uuid=$(echo "$result" | cut -d'|' -f3)
    OPENED_TCP_PORTS+=("$REALITY_PORT")

    SUMMARY_LINES+=("Exit «${EXIT_SELF_LABEL}»: Reality на порту ${REALITY_PORT}, домен-заглушка https://${FAKE_DOMAIN}/")
    SUMMARY_LINES+=("  IP этого сервера:  ${PUBLIC_IP}")
    SUMMARY_LINES+=("  Порт:              ${REALITY_PORT}")
    SUMMARY_LINES+=("  SNI / serverName:  ${FAKE_DOMAIN}")
    SUMMARY_LINES+=("  Reality publicKey: ${pub}")
    SUMMARY_LINES+=("  shortId:           ${shortid}")
  else
    warn "Без сертификата для $FAKE_DOMAIN Reality-inbound не создан. Проверьте DNS/порт 80 и запустите setup.sh ещё раз."
    SUMMARY_LINES+=("Exit «${EXIT_SELF_LABEL}»: Reality НЕ создан — не удалось выпустить сертификат для $FAKE_DOMAIN (см. предупреждения выше).")
  fi

  if [ "$EXIT_HYSTERIA_ENABLED" = "yes" ]; then
    if [ -z "${HY_PORT:-}" ]; then HY_PORT=$(pick_port udp); fi
    ensure_dns_record "$HY_DOMAIN" "$PUBLIC_IP"
    if issue_cert "$HY_DOMAIN"; then
      deploy_fake_site "$HY_DOMAIN"
      systemctl reload nginx >> "$LOG_FILE" 2>&1 || true
      create_hysteria2_inbound "$HY_PORT" "$HY_DOMAIN" "Hysteria2 — ${EXIT_SELF_LABEL}"
      OPENED_UDP_PORTS+=("$HY_PORT")
      SUMMARY_LINES+=("Hysteria2 на UDP-порту ${HY_PORT}, домен ${HY_DOMAIN}")
    else
      warn "Без сертификата для $HY_DOMAIN Hysteria2-inbound не создан. Проверьте DNS/порт 80 и запустите setup.sh ещё раз."
      SUMMARY_LINES+=("Hysteria2 НЕ создан — не удалось выпустить сертификат для $HY_DOMAIN (см. предупреждения выше).")
    fi
  fi

  SUMMARY_LINES+=("")
  SUMMARY_LINES+=("На этом сервере клиенты не создаются. Чтобы подключить входной (RU) сервер:")
  SUMMARY_LINES+=("  1. Откройте панель этого сервера и добавьте одного клиента в inbound «${remark}» — по одному клиенту на каждый входной сервер.")
  SUMMARY_LINES+=("  2. Скопируйте UUID этого клиента и передайте вместе с данными выше на входной сервер для настройки outbound.")
}

# =============================================================================
# Firewall
# =============================================================================

setup_firewall(){
  log "Настраиваю ufw..."
  ufw allow "${SSH_PORT}/tcp" comment 'SSH' >> "$LOG_FILE" 2>&1 || true
  ufw allow 443/tcp comment 'HTTPS (nginx/панель/фейковые сайты)' >> "$LOG_FILE" 2>&1 || true
  if [ "$DNS_MODE" = "manual" ]; then
    ufw allow 80/tcp comment 'HTTP-01 (acme.sh --standalone, продление сертификатов)' >> "$LOG_FILE" 2>&1 || true
  fi

  local p
  for p in "${OPENED_TCP_PORTS[@]:-}"; do
    [ -n "$p" ] && ufw allow "${p}/tcp" comment 'Xray inbound' >> "$LOG_FILE" 2>&1 || true
  done
  for p in "${OPENED_UDP_PORTS[@]:-}"; do
    [ -n "$p" ] && ufw allow "${p}/udp" comment 'Xray inbound' >> "$LOG_FILE" 2>&1 || true
  done

  ufw default deny incoming >> "$LOG_FILE" 2>&1 || true
  ufw default allow outgoing >> "$LOG_FILE" 2>&1 || true
  ufw --force enable >> "$LOG_FILE" 2>&1 || die "Не удалось включить ufw."
  log "ufw включен. Панель 3x-ui наружу не открыта (слушает только 127.0.0.1)."
}

setup_fail2ban(){
  log "Настраиваю fail2ban..."
  cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
bantime = 3600
findtime = 600
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORT}

[nginx-botsearch]
enabled = true
EOF
  systemctl enable --now fail2ban >> "$LOG_FILE" 2>&1 || true
  systemctl restart fail2ban >> "$LOG_FILE" 2>&1 || warn "fail2ban не перезапустился, проверьте: systemctl status fail2ban"
  log "fail2ban настроен (защита sshd + базовая защита nginx от сканеров)."
  warn "Панель защищена в первую очередь длинным случайным путём и сложным паролем — fail2ban не видит неудачные попытки входа в саму панель, так как API отвечает статусом 200 при любом исходе."
}

# =============================================================================
# Секреты и сводка
# =============================================================================

save_state(){
  {
    echo "ROLE=$ROLE"
    echo "ROOT_DOMAIN=$ROOT_DOMAIN"
    echo "CF_ZONE_ID=$CF_ZONE_ID"
    echo "PUBLIC_IP=$PUBLIC_IP"
    echo "SSH_PORT=$SSH_PORT"
    echo "PORT_RANGE_START=$PORT_RANGE_START"
    echo "PORT_RANGE_END=$PORT_RANGE_END"
    echo "PANEL_DOMAIN=$PANEL_DOMAIN"
    echo "PANEL_PATH=$PANEL_PATH"
    echo "PANEL_PORT=$PANEL_PORT"
    echo "PANEL_USER=$PANEL_USER"
    echo "PANEL_PASS=$PANEL_PASS"
    echo "SUB_DOMAIN=$SUB_DOMAIN"
    echo "SUB_PATH=$SUB_PATH"
    echo "SUB_PORT=$SUB_PORT"
    echo "USED_LABELS='${USED_LABELS}'"
    echo "USED_TEMPLATES='${USED_TEMPLATES}'"
    echo "USED_PORTS='${USED_PORTS}'"
    if [ "$ROLE" = "input" ]; then
      echo "EXIT_COUNT=$EXIT_COUNT"
      echo "HYSTERIA_ENABLED=$HYSTERIA_ENABLED"
      echo "WIREGUARD_ENABLED=$WIREGUARD_ENABLED"
      local i
      for ((i=1; i<=EXIT_COUNT; i++)); do
        for suffix in FAKE_DOMAIN REALITY_PORT HY_DOMAIN HY_PORT; do
          local vn="DIR_${i}_${suffix}"
          [ -n "${!vn:-}" ] && echo "${vn}=${!vn}"
        done
        local lv="EXIT_LABEL_${i}"
        echo "${lv}=${!lv}"
      done
      [ -n "${WG_PORT:-}" ] && echo "WG_PORT=$WG_PORT"
    else
      echo "EXIT_SELF_LABEL=$EXIT_SELF_LABEL"
      echo "EXIT_HYSTERIA_ENABLED=$EXIT_HYSTERIA_ENABLED"
      echo "FAKE_DOMAIN=$FAKE_DOMAIN"
      echo "REALITY_PORT=$REALITY_PORT"
      [ -n "${HY_DOMAIN:-}" ] && echo "HY_DOMAIN=$HY_DOMAIN"
      [ -n "${HY_PORT:-}" ] && echo "HY_PORT=$HY_PORT"
    fi
  } > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  touch "$INSTALL_MARKER"
}

save_secrets(){
  {
    echo "=== Секреты 3x-ui (сгенерировано $(date '+%Y-%m-%d %H:%M:%S')) ==="
    echo "Логин панели:    $PANEL_USER"
    echo "Пароль панели:   $PANEL_PASS"
    echo "URL панели:      https://${PANEL_DOMAIN}${PANEL_PATH}"
    echo "URL подписки:    https://${SUB_DOMAIN}${SUB_PATH}"
    echo "Cloudflare Token: (не сохранён в открытом виде здесь, см. .env)"
  } > "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE"
}

print_summary(){
  echo
  echo "============================================================"
  echo " Установка завершена"
  echo "============================================================"
  echo "Роль сервера:   $([ "$ROLE" = "input" ] && echo "Входной (Россия)" || echo "Выходной (exit)")"
  echo "IP сервера:     $PUBLIC_IP"
  echo
  echo "Панель:         https://${PANEL_DOMAIN}${PANEL_PATH}"
  echo "Логин:          $PANEL_USER"
  echo "Пароль:         $PANEL_PASS"
  echo "  (логин и пароль также сохранены в $SECRETS_FILE, chmod 600)"
  echo
  echo "Подписка:       https://${SUB_DOMAIN}${SUB_PATH}"
  echo
  for line in "${SUMMARY_LINES[@]}"; do
    echo "$line"
  done
  echo
  echo "Сертификаты лежат в: $CERTS_DIR/<домен>/fullchain.pem и privkey.pem"
  echo "Лог установки:       $LOG_FILE"
  echo "Файл состояния:      $STATE_FILE (используется для идемпотентных повторных запусков)"
  if [ ${#WARNINGS[@]} -gt 0 ]; then
    echo
    echo "------------------------------------------------------------"
    echo "Обратите внимание на предупреждения (${#WARNINGS[@]}):"
    local w
    for w in "${WARNINGS[@]}"; do
      echo "  - $w"
    done
    echo "------------------------------------------------------------"
  fi
  echo
  echo "============================================================"
}

# =============================================================================
# main
# =============================================================================

main(){
  banner
  disable_bracketed_paste
  require_root
  check_os
  init_dirs
  extract_embedded_templates
  check_ports_free
  load_env_file

  collect_common_answers
  if [ "$ROLE" = "input" ]; then
    collect_input_role_answers
  else
    collect_exit_role_answers
  fi
  check_unique_domains
  confirm_and_summarize

  install_packages
  detect_public_ip
  if [ "$DNS_MODE" = "cloudflare" ]; then
    resolve_cf_zone
  fi
  setup_acme
  install_3xui
  configure_panel
  setup_panel_and_sub_domains

  if [ "$ROLE" = "input" ]; then
    setup_role_input
  else
    setup_role_exit
  fi

  setup_firewall
  setup_fail2ban

  save_state
  save_secrets
  print_summary
}

main "$@"
